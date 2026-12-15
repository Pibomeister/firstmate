#!/usr/bin/env python3
"""Deterministic, zero-dependency supervisor session replay harness.

Replays a sanitized JSONL event trace (schema fm-session-replay.v1) of
synthetic clock ticks, durable orders, dispatch-log transitions, wake queue
events, wake drains/acks, and boundary invariant checks inside an isolated
temporary FM_HOME with zero live side effects.

Usage:
  python3 -B tools/replay/replay_captain_session.py --trace <path.jsonl>
      [--repo-root <dir>] [--verify-determinism] [--json]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

SCHEMA_VERSION = "fm-session-replay.v1"

# Mirrors bin/fm-secret-lib.sh credential patterns plus private host paths.
SECRET_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"(^|[^a-z0-9])(gh[pousr]_|github_pat_)[a-z0-9_]", re.IGNORECASE),
    re.compile(r"x-access-token", re.IGNORECASE),
    re.compile(r"authorization\s*:", re.IGNORECASE),
    re.compile(r"(^|[^a-z0-9])bearer\s+\S+", re.IGNORECASE),
    re.compile(r"https?://[^/\s@]+@", re.IGNORECASE),
    re.compile(r"://[^/\s@]+:[^/\s@]*@", re.IGNORECASE),
    re.compile(r"(^|[^a-z0-9])sk-[a-z0-9_-]{8,}", re.IGNORECASE),
    re.compile(r"(^|[^a-z0-9])(akia|asia)[a-z0-9]{16}", re.IGNORECASE),
    re.compile(
        r"""(token|password|passwd|pwd|secret|secret[_-]?key|api[_-]?key|access[_-]?key)["']?\s*[=:]\s*\S+""",
        re.IGNORECASE,
    ),
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY", re.IGNORECASE),
)

HOST_PATH_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"(^|[\s\"'=:(,])/(?:Users|home)/[A-Za-z0-9._-]+/"),
    re.compile(r"[A-Za-z]:(?:\\{1,2}|/)Users(?:\\{1,2}|/)[A-Za-z0-9._-]+(?:\\{1,2}|/)", re.IGNORECASE),
)

VALID_EVENTS = frozenset(
    {
        "header",
        "tick",
        "order_send",
        "order_ack",
        "order_finish",
        "order_verify",
        "order_pickup",
        "dispatch_received",
        "dispatch_queued",
        "dispatch_blocked",
        "dispatch_dispatched",
        "dispatch_overdue",
        "dispatch_open",
        "wake_enqueue",
        "wake_drain",
        "wake_ack",
        "state_verify",
    }
)

VALID_WAKE_KINDS = frozenset({"signal", "stale", "check", "heartbeat", "incident"})

WAKE_ACK_RE = re.compile(
    r"--ack-through\s+(\d+)\s+--recovery-generation\s+([A-Za-z0-9._-]+)"
)
ORDER_SENT_RE = re.compile(
    r"^(?:queued|sent|replay|resent|redelivered)\s+([0-9]+-[0-9a-f]{8})\b",
    re.MULTILINE,
)
ORDER_ID_RE = re.compile(r"[0-9]+-[0-9a-f]{8}")
ALIAS_RE = re.compile(r"[A-Za-z][A-Za-z0-9._-]{0,63}")
GOAL_RE = re.compile(r"[A-Za-z0-9._-]+")


class ReplayError(Exception):
    """Raised when a trace is invalid, unsafe, or fails replay assertions."""


def check_text_sanitized(text: str, location: str) -> None:
    """Fail closed if text contains secret-like values or private host paths."""
    for pat in SECRET_PATTERNS:
        if pat.search(text):
            raise ReplayError(f"{location}: refused unsanitized secret-like content")
    for pat in HOST_PATH_PATTERNS:
        if pat.search(text):
            raise ReplayError(f"{location}: refused host-specific home path in trace")


def scan_decoded_object(value: Any, location: str) -> None:
    """Recursively scan all decoded JSON strings (keys and values) post-parse."""
    if isinstance(value, str):
        check_text_sanitized(value, location)
    elif isinstance(value, list):
        for item in value:
            scan_decoded_object(item, location)
    elif isinstance(value, dict):
        for k, v in value.items():
            if isinstance(k, str):
                check_text_sanitized(k, location)
            scan_decoded_object(v, location)


def scan_trace_sanitization(raw_text: str, trace_path: Path) -> None:
    """Fail closed on raw trace text before parsing JSON."""
    for lineno, line in enumerate(raw_text.splitlines(), start=1):
        check_text_sanitized(line, f"{trace_path}:{lineno}")


def load_trace(trace_path: Path) -> tuple[str, int, list[dict[str, Any]]]:
    """Parse and validate a fm-session-replay.v1 JSONL trace."""
    if trace_path.is_symlink() or not trace_path.is_file():
        raise ReplayError(f"trace must be a regular non-symlink file: {trace_path}")
    raw_text = trace_path.read_text(encoding="utf-8")
    scan_trace_sanitization(raw_text, trace_path)

    name = trace_path.stem
    initial_epoch = 1700000000
    events: list[dict[str, Any]] = []
    seen_header = False

    for lineno, raw_line in enumerate(raw_text.splitlines(), start=1):
        stripped = raw_line.strip()
        if not stripped:
            continue
        try:
            obj = json.loads(stripped)
        except json.JSONDecodeError as exc:
            raise ReplayError(f"{trace_path}:{lineno}: invalid JSON: {exc}") from exc
        if not isinstance(obj, dict):
            raise ReplayError(f"{trace_path}:{lineno}: trace entry must be a JSON object")
        # Scan decoded JSON values too so \uXXXX or \/ escapes cannot bypass checks.
        scan_decoded_object(obj, f"{trace_path}:{lineno}")
        ev = obj.get("event")
        if not isinstance(ev, str) or ev not in VALID_EVENTS:
            raise ReplayError(f"{trace_path}:{lineno}: unknown event {ev!r}")

        if ev == "header":
            if seen_header or events:
                raise ReplayError(f"{trace_path}:{lineno}: header must appear once at start")
            if obj.get("schema") != SCHEMA_VERSION:
                raise ReplayError(
                    f"{trace_path}:{lineno}: expected schema {SCHEMA_VERSION!r}"
                )
            if "name" in obj:
                if not isinstance(obj["name"], str) or not obj["name"].strip():
                    raise ReplayError(f"{trace_path}:{lineno}: invalid header name")
                name = obj["name"].strip()
            if "initial_epoch" in obj:
                ep = obj["initial_epoch"]
                if not isinstance(ep, int) or isinstance(ep, bool) or ep < 0:
                    raise ReplayError(f"{trace_path}:{lineno}: invalid initial_epoch")
                initial_epoch = ep
            seen_header = True
            continue

        obj["_line"] = lineno
        events.append(obj)

    if not events:
        raise ReplayError(f"{trace_path}: trace contains no replay events")
    return name, initial_epoch, events


def make_date_shim(shim_dir: Path, real_date: str) -> None:
    """Create a synthetic-clock date shim honoring FM_TEST_SEAM=1 and FM_NOW."""
    shim_path = shim_dir / "date"
    script = f"""#!/usr/bin/env bash
set -eu
REAL_DATE={shlex.quote(real_date)}
if [ "${{FM_TEST_SEAM:-}}" = 1 ]; then
  case "${{FM_NOW:-}}" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$#" -eq 1 ] && [ "$1" = "+%s" ]; then
        printf '%s\\n' "$FM_NOW"
        exit 0
      fi
      if [ "$#" -eq 2 ] && [ "$1" = "-u" ] && [ "$2" = "+%Y-%m-%dT%H:%M:%SZ" ]; then
        "$REAL_DATE" -u -r "$FM_NOW" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \\
          || "$REAL_DATE" -u -d "@$FM_NOW" '+%Y-%m-%dT%H:%M:%SZ'
        exit 0
      fi
      ;;
  esac
fi
exec "$REAL_DATE" "$@"
"""
    shim_path.write_text(script, encoding="utf-8", newline="\n")
    shim_path.chmod(shim_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def build_isolated_env(
    fm_home: Path,
    shim_dir: Path,
    tmp_dir: Path,
    epoch: int,
    base_path: str,
) -> dict[str, str]:
    """Build a scrubbed, hermetic environment with zero ambient harness variables."""
    return {
        "PATH": f"{shim_dir}{os.pathsep}{base_path}",
        "HOME": str(tmp_dir),
        "TMPDIR": str(tmp_dir),
        "LANG": "C.UTF-8",
        "LC_ALL": "C",
        "TZ": "UTC0",
        "FM_HOME": str(fm_home),
        "FM_TEST_SEAM": "1",
        "FM_NOW": str(epoch),
        "FM_DISPATCH_NOW": str(epoch),
        "FM_SUPERVISION_ACTOR": "main",
        "FM_WAKE_DRAIN_PRESENTATION_TIMEOUT": "30",
    }


def normalize_text(text: str, fm_home: Path, repo_root: Path, gen_tokens: set[str]) -> str:
    """Canonicalize ephemeral paths, generation tokens, and PIDs for determinism."""
    out = text.replace(str(fm_home.resolve()), "<FM_HOME>")
    out = out.replace(str(fm_home), "<FM_HOME>")
    out = out.replace(str(repo_root.resolve()), "<FM_ROOT>")
    out = out.replace(str(repo_root), "<FM_ROOT>")
    for tok in sorted(gen_tokens, key=len, reverse=True):
        if tok:
            out = out.replace(tok, "<RECOVERY_GEN>")
    out = re.sub(r"(--recovery-generation\s+)[A-Za-z0-9._-]+", r"\1<RECOVERY_GEN>", out)
    out = re.sub(r"\bpid=[0-9]+\b", "pid=<PID>", out)
    return out


def require_str(obj: dict[str, Any], key: str, lineno: int) -> str:
    val = obj.get(key)
    if not isinstance(val, str) or not val:
        raise ReplayError(f"line {lineno}: field {key!r} must be a non-empty string")
    return val


def require_goal(obj: dict[str, Any], lineno: int) -> str:
    goal = require_str(obj, "goal", lineno)
    if not GOAL_RE.fullmatch(goal):
        raise ReplayError(f"line {lineno}: invalid goal id {goal!r}")
    return goal


def resolve_order_target(target: str, aliases: dict[str, str], lineno: int) -> str:
    if target in aliases:
        return aliases[target]
    if ORDER_ID_RE.fullmatch(target):
        return target
    raise ReplayError(f"line {lineno}: unknown order target or alias {target!r}")


def run_cmd(
    argv: list[str],
    env: dict[str, str],
    cwd: Path,
    timeout: int = 30,
) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            argv,
            env=env,
            cwd=str(cwd),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise ReplayError(f"command timed out after {timeout}s: {argv[0]}") from exc


def replay_once(
    trace_name: str,
    initial_epoch: int,
    events: list[dict[str, Any]],
    repo_root: Path,
) -> dict[str, Any]:
    """Execute one isolated replay run and return its normalized transcript."""
    bash_bin = shutil.which("bash")
    real_date = shutil.which("date")
    if not bash_bin:
        raise ReplayError("bash is required for replay execution")
    if not real_date:
        raise ReplayError("date is required for replay execution")

    bin_dir = repo_root / "bin"
    required_scripts = (
        bin_dir / "fm-order.sh",
        bin_dir / "fm-wake-drain.sh",
        bin_dir / "fm-wake-lib.sh",
        bin_dir / "fm-dispatch-log.sh",
        bin_dir / "fm-state-verify.sh",
    )
    for script in required_scripts:
        if not script.is_file():
            raise ReplayError(f"missing required script under repo root: {script}")

    base_path = os.environ.get("PATH", "/usr/bin:/bin")
    current_epoch = initial_epoch
    aliases: dict[str, str] = {}
    last_ack_seq: str | None = None
    last_ack_gen: str | None = None
    seen_gens: set[str] = set()
    step_records: list[dict[str, Any]] = []

    with tempfile.TemporaryDirectory(prefix="fm-replay-") as tmp_str:
        tmp_root = Path(tmp_str)
        fm_home = tmp_root / "home"
        shim_dir = tmp_root / "shimbin"
        work_tmp = tmp_root / "tmp"
        (fm_home / "state").mkdir(parents=True)
        (fm_home / "data").mkdir(parents=True)
        (fm_home / "config").mkdir(parents=True)
        shim_dir.mkdir(parents=True)
        work_tmp.mkdir(parents=True)
        make_date_shim(shim_dir, real_date)

        for idx, ev_obj in enumerate(events, start=1):
            ev = ev_obj["event"]
            lineno = int(ev_obj.get("_line", idx))
            env = build_isolated_env(fm_home, shim_dir, work_tmp, current_epoch, base_path)
            resolved_meta: dict[str, Any] = {}

            if ev == "tick":
                new_epoch = ev_obj.get("epoch")
                if (
                    not isinstance(new_epoch, int)
                    or isinstance(new_epoch, bool)
                    or new_epoch < current_epoch
                ):
                    raise ReplayError(
                        f"line {lineno}: tick epoch {new_epoch!r} must be >= {current_epoch}"
                    )
                current_epoch = new_epoch
                step_records.append(
                    {
                        "step": idx,
                        "event": ev,
                        "epoch": current_epoch,
                        "exit_code": 0,
                        "stdout": "",
                        "stderr": "",
                        "resolved": {"epoch": current_epoch},
                    }
                )
                continue

            if ev == "order_send":
                kind = ev_obj.get("kind", "order")
                if kind not in ("order", "hold"):
                    raise ReplayError(f"line {lineno}: invalid order kind {kind!r}")
                body = require_str(ev_obj, "body", lineno)
                sender = ev_obj.get("from", "replay")
                if not isinstance(sender, str) or not sender:
                    raise ReplayError(f"line {lineno}: invalid sender")
                argv = [bash_bin, str(bin_dir / "fm-order.sh"), "send"]
                if kind == "hold":
                    argv.append("--hold")
                argv.extend(["--from", sender, "--", body])
                proc = run_cmd(argv, env, fm_home)
                match = ORDER_SENT_RE.search(proc.stdout)
                if match:
                    order_id = match.group(1)
                    resolved_meta["order_id"] = order_id
                    alias = ev_obj.get("alias")
                    if alias is not None:
                        if not isinstance(alias, str) or not ALIAS_RE.fullmatch(alias):
                            raise ReplayError(f"line {lineno}: invalid alias {alias!r}")
                        aliases[alias] = order_id
                        resolved_meta["alias"] = alias
            elif ev == "order_ack":
                target = require_str(ev_obj, "target", lineno)
                order_id = resolve_order_target(target, aliases, lineno)
                resolved_meta["order_id"] = order_id
                proc = run_cmd([bash_bin, str(bin_dir / "fm-order.sh"), "ack", order_id], env, fm_home)
            elif ev == "order_finish":
                target = require_str(ev_obj, "target", lineno)
                order_id = resolve_order_target(target, aliases, lineno)
                outcome_state = ev_obj.get("outcome_state")
                if outcome_state not in ("done", "parked"):
                    raise ReplayError(
                        f"line {lineno}: outcome_state must be 'done' or 'parked'"
                    )
                outcome = require_str(ev_obj, "outcome", lineno)
                resolved_meta["order_id"] = order_id
                proc = run_cmd(
                    [
                        bash_bin,
                        str(bin_dir / "fm-order.sh"),
                        "finish",
                        order_id,
                        outcome_state,
                        "--",
                        outcome,
                    ],
                    env,
                    fm_home,
                )
            elif ev == "order_verify":
                target = require_str(ev_obj, "target", lineno)
                order_id = resolve_order_target(target, aliases, lineno)
                resolved_meta["order_id"] = order_id
                proc = run_cmd(
                    [bash_bin, str(bin_dir / "fm-order.sh"), "verify", order_id], env, fm_home
                )
            elif ev == "order_pickup":
                proc = run_cmd([bash_bin, str(bin_dir / "fm-order.sh"), "pickup"], env, fm_home)
            elif ev == "dispatch_received":
                goal = require_goal(ev_obj, lineno)
                summary = require_str(ev_obj, "summary", lineno)
                argv = [
                    bash_bin,
                    str(bin_dir / "fm-dispatch-log.sh"),
                    "received",
                    goal,
                    "--summary",
                    summary,
                ]
                project = ev_obj.get("project")
                if project is not None:
                    if not isinstance(project, str) or not project.strip():
                        raise ReplayError(f"line {lineno}: invalid project")
                    argv.extend(["--project", project])
                proc = run_cmd(argv, env, fm_home)
            elif ev in ("dispatch_queued", "dispatch_blocked"):
                goal = require_goal(ev_obj, lineno)
                reason = require_str(ev_obj, "reason", lineno)
                subcmd = "queued" if ev == "dispatch_queued" else "blocked"
                proc = run_cmd(
                    [
                        bash_bin,
                        str(bin_dir / "fm-dispatch-log.sh"),
                        subcmd,
                        goal,
                        "--reason",
                        reason,
                    ],
                    env,
                    fm_home,
                )
            elif ev == "dispatch_dispatched":
                goal = require_goal(ev_obj, lineno)
                task = require_str(ev_obj, "task", lineno)
                argv = [
                    bash_bin,
                    str(bin_dir / "fm-dispatch-log.sh"),
                    "dispatched",
                    goal,
                    "--task",
                    task,
                ]
                note = ev_obj.get("note")
                if note is not None:
                    if not isinstance(note, str) or not note.strip():
                        raise ReplayError(f"line {lineno}: invalid note")
                    argv.extend(["--note", note])
                proc = run_cmd(argv, env, fm_home)
            elif ev == "dispatch_overdue":
                proc = run_cmd(
                    [bash_bin, str(bin_dir / "fm-dispatch-log.sh"), "overdue"], env, fm_home
                )
            elif ev == "dispatch_open":
                proc = run_cmd(
                    [bash_bin, str(bin_dir / "fm-dispatch-log.sh"), "open"], env, fm_home
                )
            elif ev == "wake_enqueue":
                wake_kind = require_str(ev_obj, "wake_kind", lineno)
                if wake_kind not in VALID_WAKE_KINDS:
                    raise ReplayError(f"line {lineno}: invalid wake_kind {wake_kind!r}")
                key = require_str(ev_obj, "key", lineno)
                payload = require_str(ev_obj, "payload", lineno)
                proc = run_cmd(
                    [
                        bash_bin,
                        "-c",
                        '. "$1" && fm_wake_append "$2" "$3" "$4"',
                        "_",
                        str(bin_dir / "fm-wake-lib.sh"),
                        wake_kind,
                        key,
                        payload,
                    ],
                    env,
                    fm_home,
                )
            elif ev == "wake_drain":
                proc = run_cmd([bash_bin, str(bin_dir / "fm-wake-drain.sh")], env, fm_home)
                m = WAKE_ACK_RE.search(proc.stderr)
                if m:
                    last_ack_seq = m.group(1)
                    last_ack_gen = m.group(2)
                    seen_gens.add(last_ack_gen)
                    resolved_meta["ack_through"] = int(last_ack_seq)
            elif ev == "wake_ack":
                seq_val = ev_obj.get("seq", "last")
                gen_val = ev_obj.get("generation", "last")
                if seq_val == "last":
                    if last_ack_seq is None:
                        raise ReplayError(
                            f"line {lineno}: wake_ack seq='last' requires a prior wake_drain"
                        )
                    seq_str = last_ack_seq
                elif isinstance(seq_val, int) and not isinstance(seq_val, bool) and seq_val >= 0:
                    seq_str = str(seq_val)
                else:
                    raise ReplayError(f"line {lineno}: invalid wake_ack seq {seq_val!r}")
                if gen_val == "last":
                    if last_ack_gen is None:
                        raise ReplayError(
                            f"line {lineno}: wake_ack generation='last' requires a prior wake_drain"
                        )
                    gen_str = last_ack_gen
                elif isinstance(gen_val, str) and gen_val:
                    gen_str = gen_val
                else:
                    raise ReplayError(f"line {lineno}: invalid wake_ack generation")
                resolved_meta["ack_through"] = int(seq_str)
                proc = run_cmd(
                    [
                        bash_bin,
                        str(bin_dir / "fm-wake-drain.sh"),
                        "--ack-through",
                        seq_str,
                        "--recovery-generation",
                        gen_str,
                    ],
                    env,
                    fm_home,
                )
            elif ev == "state_verify":
                proc = run_cmd(
                    [
                        bash_bin,
                        str(bin_dir / "fm-state-verify.sh"),
                        "--home",
                        str(fm_home),
                        "--json",
                    ],
                    env,
                    fm_home,
                )
            else:
                raise ReplayError(f"line {lineno}: unhandled event {ev!r}")

            norm_out = normalize_text(proc.stdout, fm_home, repo_root, seen_gens)
            norm_err = normalize_text(proc.stderr, fm_home, repo_root, seen_gens)

            if "expect_exit" in ev_obj:
                want_rc = ev_obj["expect_exit"]
                if not isinstance(want_rc, int) or isinstance(want_rc, bool):
                    raise ReplayError(f"line {lineno}: expect_exit must be an integer")
                if proc.returncode != want_rc:
                    raise ReplayError(
                        f"step {idx} ({ev}): expected exit {want_rc}, got {proc.returncode}; "
                        f"stdout={norm_out!r} stderr={norm_err!r}"
                    )
            if "expect_stdout_contains" in ev_obj:
                stdout_needles = ev_obj["expect_stdout_contains"]
                if not isinstance(stdout_needles, list):
                    raise ReplayError(f"line {lineno}: expect_stdout_contains must be a list")
                for needle in stdout_needles:
                    if not isinstance(needle, str):
                        raise ReplayError(
                            f"line {lineno}: expect_stdout_contains entries must be str"
                        )
                    if needle not in norm_out:
                        raise ReplayError(
                            f"step {idx} ({ev}): stdout missing expected substring {needle!r}; "
                            f"got {norm_out!r}"
                        )
            if "expect_stderr_contains" in ev_obj:
                stderr_needles = ev_obj["expect_stderr_contains"]
                if not isinstance(stderr_needles, list):
                    raise ReplayError(f"line {lineno}: expect_stderr_contains must be a list")
                for needle in stderr_needles:
                    if not isinstance(needle, str):
                        raise ReplayError(
                            f"line {lineno}: expect_stderr_contains entries must be str"
                        )
                    if needle not in norm_err:
                        raise ReplayError(
                            f"step {idx} ({ev}): stderr missing expected substring {needle!r}; "
                            f"got {norm_err!r}"
                        )

            step_records.append(
                {
                    "step": idx,
                    "event": ev,
                    "epoch": current_epoch,
                    "exit_code": proc.returncode,
                    "stdout": norm_out,
                    "stderr": norm_err,
                    "resolved": resolved_meta,
                }
            )

        # Always run final read-only boundary invariant check on the replayed home.
        final_env = build_isolated_env(fm_home, shim_dir, work_tmp, current_epoch, base_path)
        verify_proc = run_cmd(
            [
                bash_bin,
                str(bin_dir / "fm-state-verify.sh"),
                "--home",
                str(fm_home),
                "--json",
            ],
            final_env,
            fm_home,
        )
        norm_verify_out = normalize_text(verify_proc.stdout, fm_home, repo_root, seen_gens)
        try:
            verify_json = json.loads(norm_verify_out)
        except json.JSONDecodeError as exc:
            raise ReplayError(
                f"final state-verify emitted invalid JSON: {norm_verify_out!r}"
            ) from exc

    canonical_payload = {
        "schema": SCHEMA_VERSION,
        "trace": trace_name,
        "final_epoch": current_epoch,
        "step_count": len(step_records),
        "steps": step_records,
        "final_state_verify": verify_json,
    }
    digest = hashlib.sha256(
        json.dumps(canonical_payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    ).hexdigest()
    canonical_payload["transcript_sha256"] = digest
    return canonical_payload


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Replay a sanitized Firstmate supervisor session JSONL trace deterministically."
    )
    parser.add_argument("--trace", type=Path, required=True, help="Path to JSONL trace file")
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parents[2],
        help="Path to Firstmate repository root (default: inferred from script location)",
    )
    parser.add_argument(
        "--verify-determinism",
        action="store_true",
        help="Run the trace twice in separate isolated homes and fail if normalized outputs differ",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON summary")
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    try:
        trace_name, initial_epoch, events = load_trace(args.trace)
        run1 = replay_once(trace_name, initial_epoch, events, repo_root)
        determinism_verified = False
        if args.verify_determinism:
            run2 = replay_once(trace_name, initial_epoch, events, repo_root)
            if run1 != run2:
                raise ReplayError(
                    "determinism check failed: two isolated replay runs diverged "
                    f"(sha1={run1['transcript_sha256']} sha2={run2['transcript_sha256']})"
                )
            determinism_verified = True
    except ReplayError as exc:
        print(f"replay: error: {exc}", file=sys.stderr)
        return 1

    run1["determinism_verified"] = determinism_verified
    state_ok = bool(run1["final_state_verify"].get("ok"))

    if args.json:
        print(json.dumps(run1, indent=2, sort_keys=True))
    else:
        print(
            f"replay: trace={run1['trace']} steps={run1['step_count']} "
            f"state_ok={str(state_ok).lower()} "
            f"determinism_verified={str(determinism_verified).lower()} "
            f"sha256={run1['transcript_sha256']}"
        )

    return 0 if state_ok else 1


if __name__ == "__main__":
    sys.exit(main())
