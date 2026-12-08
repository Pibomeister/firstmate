# RFC: Deterministic Supervisor Session Record and Replay

## Status

Prototype design document accompanying `bin/fm-state-verify.sh` and `tools/replay/replay_captain_session.py`.
This document describes the architecture, sanitized trace format, isolation boundary, and rollout path for deterministic primary-session replay.

## Problem

Multi-turn supervision regressions in Firstmate involve interactions across durable orders (`bin/fm-order.sh`), the dispatch SLA ledger (`bin/fm-dispatch-log.sh`), the wake queue and append-only wake ledger (`bin/fm-wake-lib.sh`, `bin/fm-wake-drain.sh`, `bin/fm-wake-ledger-lib.sh`), and task metadata (`state/*.meta`).
Reproducing a multi-turn sequence against live harnesses requires real terminals, real wall-clock waits, and ambient host state that varies across runs.
Without a deterministic record-and-replay boundary, regressions discovered in overnight supervision can only be approximated by hand-crafted single-command fixtures.

## Goals and Non-Goals

Goals:
- Replay a recorded timeline of clock ticks, durable orders, dispatch-log transitions, wake queue arrivals, wake drains, and boundary invariant checks against the real tracked `bin/` entrypoints.
- Execute every replay inside an isolated temporary `FM_HOME` with zero live side effects on the caller's home, terminals, git repositories, or remote forges.
- Guarantee byte-identical normalized decision transcripts across repeated runs on the same trace (`--verify-determinism`).
- Enforce a fail-closed sanitization boundary that rejects traces containing secret-like values or host-specific home paths before execution.

Non-goals:
- Recording or replaying live LLM model responses or vendor terminal keystrokes.
- Replacing live harness E2E suites or `bin/fm-soak-record.sh`.
- Persisting unredacted operator chat transcripts inside tracked repository files.

## Architecture

The replay architecture pairs two deterministic primitives:

1. **Boundary invariant verifier (`bin/fm-state-verify.sh`)**:
   A read-only, Bash 3.2-compatible checker that validates runtime state invariants across `FM_HOME` without creating or mutating any path.
   It checks symlink refusal, session lock and handle shape, order state exclusivity across `pending/`, `acked/`, `done/`, and `parked/`, outcome pairing, `dispatch-log.tsv` transition hygiene, `state/*.meta` duplicate-key conflicts, wake-queue vs `wake-ledger.tsv` disjointness and sequence monotonicity, and `config/merge-gate.json` bounds (`yellow_max_* <= green_max_*`).
2. **Deterministic replay engine (`tools/replay/replay_captain_session.py`)**:
   A zero-dependency Python 3 driver that creates a fresh temporary `FM_HOME`, scrubs ambient harness and terminal variables, pins synthetic time, executes each trace event through the real tracked scripts, and runs `bin/fm-state-verify.sh --json` at trace boundaries and completion.

### Environment Scrubbing and Synthetic Clock Seam

Every subprocess spawned by the replay engine receives an allowlisted environment containing only `PATH`, isolated `HOME` and `TMPDIR`, `LANG=C.UTF-8`, `LC_ALL=C`, `TZ=UTC0`, `FM_HOME`, `FM_TEST_SEAM=1`, `FM_NOW`, `FM_DISPATCH_NOW`, `FM_SUPERVISION_ACTOR=main`, and `FM_WAKE_DRAIN_PRESENTATION_TIMEOUT=30`.
Ambient harness and multiplexer variables (`CLAUDE*`, `CODEX*`, `PI_*`, `HERDR_*`, `TMUX*`, `CMUX*`, `ZELLIJ*`, `PASEO_*`, `T3CODE_*`, `ORCA_*`, `SSH_*`) and external `FM_*_OVERRIDE` paths are never inherited.
Because `bin/fm-order.sh` and `bin/fm-wake-lib.sh` read `date +%s` directly while `bin/fm-clock-lib.sh` reads `FM_NOW` under `FM_TEST_SEAM=1`, the replay engine prepends a temporary `date` shim in `PATH` that honors `FM_NOW` for `+%s` and `-u +%Y-%m-%dT%H:%M:%SZ` while delegating all other calls to the real `date` binary.
Leaving `state/captain-handle` and `config/board` absent inside the temporary `FM_HOME` keeps `bin/fm-order.sh` completely offline (`nudge=none`) with zero terminal or board side effects.

## Sanitized Trace Schema (`fm-session-replay.v1`)

A trace is a UTF-8 JSONL file where each non-empty line is a JSON object carrying an `"event"` discriminator.
An optional first line with `"event": "header"` pins `"schema": "fm-session-replay.v1"`, `"name"`, and `"initial_epoch"`.

Supported event kinds:
- `tick`: advance synthetic clock to a monotonic non-decreasing integer `"epoch"`.
- `order_send`: create an `"order"` or `"hold"` via `bin/fm-order.sh send`, optionally binding a symbolic `"alias"` to the generated `<epoch>-<sha8>` ID.
- `order_ack`: acknowledge an order by alias or ID via `bin/fm-order.sh ack`.
- `order_finish`: complete an order as `"done"` or `"parked"` with `"outcome"` via `bin/fm-order.sh finish`.
- `order_verify`: query receipt status via `bin/fm-order.sh verify`.
- `order_pickup`: render open holds and orders via `bin/fm-order.sh pickup`.
- `dispatch_received`, `dispatch_queued`, `dispatch_blocked`, `dispatch_dispatched`, `dispatch_overdue`, `dispatch_open`: drive `bin/fm-dispatch-log.sh` at `FM_DISPATCH_NOW`.
- `wake_enqueue`: append a wake record via `fm_wake_append` from `bin/fm-wake-lib.sh`.
- `wake_drain`: present queued wakes via `bin/fm-wake-drain.sh` and capture the emitted `--ack-through` sequence and `--recovery-generation` token.
- `wake_ack`: acknowledge presented wakes via `bin/fm-wake-drain.sh --ack-through <seq|last> --recovery-generation <gen|last>`.
- `state_verify`: run `bin/fm-state-verify.sh --json` mid-trace to assert boundary invariants at any step.

Any step may include optional regression assertions (`"expect_exit"`, `"expect_stdout_contains"`, `"expect_stderr_contains"`).

## Normalization and Equivalence Contract

To compare independent replay runs across different temporary directories and process IDs, the engine normalizes captured `stdout` and `stderr` by replacing the temporary `FM_HOME` with `<FM_HOME>`, the repository root with `<FM_ROOT>`, ephemeral `--recovery-generation` tokens with `<RECOVERY_GEN>`, and `pid=<n>` markers with `pid=<PID>`.
The normalized step list and final `fm-state-verify.v1` JSON object are canonically serialized and hashed with SHA-256 (`transcript_sha256`).
Running with `--verify-determinism` executes the full trace twice in separate temporary homes and fails closed if any field or hash diverges.

## Privacy and Sanitization Boundary

Before creating a temporary workspace or running any shell command, the replay engine scans every trace line against the credential patterns owned by `bin/fm-secret-lib.sh` and against host-specific home directory prefixes (`/Users/...`, `/home/...`, `C:\Users\...`).
Any match aborts replay with exit code 1.
Future record exporters (for example extending `bin/fm-soak-record.sh`) must emit only sanitized structural events with synthetic identifiers and redacted free text so traces can be stored as reproducible regression fixtures without leaking private home data.

## Verification and Rollout

1. **Phase 1 (this prototype)**:
   Verify `bin/fm-state-verify.sh` and `tools/replay/replay_captain_session.py` in `tests/fm-state-verify.test.sh` using synthetic traces covering orders, holds, dispatch SLA overdue transitions, wake enqueue/drain/ack lifecycles, read-only verification, symlink refusal, and two-run determinism equivalence.
2. **Phase 2 (exporter integration)**:
   Add a read-only trace exporter that projects a bounded window of `data/orders/log.tsv`, `state/dispatch-log.tsv`, and `state/wake-ledger.tsv` from a soak archive into a sanitized `fm-session-replay.v1` JSONL file after stripping all free-text bodies and host paths.
3. **Phase 3 (session-start and watch-loop expansion)**:
   Extend replay events to cover `bin/fm-session-start.sh` read-only digests and `bin/fm-watch.sh` single-iteration triage once `bin/fm-order.sh` and `bin/fm-wake-lib.sh` adopt `bin/fm-clock-lib.sh` natively.
