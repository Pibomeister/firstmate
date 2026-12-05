# Monitor restart-budget test evidence

The Test-phase verdict is **go**. All local live scenarios and both repaired colocated suites passed. This report covers only the assigned Test phase.

Revision: `a32d58db6eb8daeb8da100485e20540bf93da95d` against `c32c711e7da74971cd5daeeb62c8cab702822f6c`, plus the test-phase repair patch recorded in `repair-receipt.json` and `test-phase-repairs.patch`.

## What ran

Real `fm-monitor-watchdog.sh run/status`, `fm-watch-arm.sh`, `fm-watch.sh`, and `fm-escalate.sh` ran in marked disposable homes under this worktree. Invalid watcher-clock input caused actual startup failures. Notifications used the supported `command:` channel and wrote only to those homes. Tmux probes targeted a nonexistent private lab socket. No installed service or operator home was changed.

The full timing scenario used the real clock and real waits. Observed intervals between budget steps were 20.40, 37.21, 74.45, 144.39, and 276.12 seconds. These include health-check and host scheduling overhead. Each interval exceeded its independently specified minimum of 15, 30, 60, 120, or 240 seconds. They are not performance measurements. The later hand-clear incident used the documented sleep-only acceleration seam. The crash scenario used the documented after-report crash seam with a valid exhausted budget.

The independent oracle is the accepted watchdog contract: opt-in only, one initial free arm plus five delayed retries, persistent count, one exhaustion page without an incident wake, recovery after health or window expiry, fail-closed invalid state, and home-scoped termination. These checks reject uncapped enabled retry loops, skipped waits, duplicate pages, stale exhaustion after successful recovery, and cross-home shutdown.

## Evidence map

| Local operator action | Observable result | Evidence |
|---|---|---|
| Run without opt-in while real watcher starts fail | Uncapped retries; no restart-budget files | `live/default-uncapped/`, `live-transcript.log` |
| Enable the budget and let real starts fail through all waits | Five waits, one exhaustion page, no incident wake, idle relaunch, second page after hand-clear | `rerun/live/delays-exhaustion-hand-clear/`, `live-retry-transcript.log` |
| Relaunch with a saved count or changed window timestamps | Resume the 60s step; keep small clock reversal; reset expired or far-future windows | `live/persist-clock-window/` |
| Restore a real healthy watcher | Clear budget and exhaustion; silently remove corrupt budget | `live/healthy-recovery/` |
| Supply corrupt state or directories at state-file paths | One page and idle, with no retry storm | `live/fail-closed-corrupt/`, `live/fail-closed-budget-dir/`, `live/fail-closed-marker-dir/` |
| Crash after reporting a valid exhausted budget, then relaunch | Persist the marker with no duplicate exhaustion notification | `live/crash-replay/` |
| Configure a failing notification command | Report send failure honestly; do not retry exhaustion send | `live/notification-failure/` |
| TERM during backoff with another home healthy | Prompt backoff exit, owner-lock release, same healthy watcher in the other home | `term-rerun/live/`, `live-term-transcript.log` |
| Check runner packing and normalized CI matrix | 28 matching lanes; modeled maximum 753166ms within 780000ms | `runner-coverage-repaired.log`, `ci-matrix-consumer.json` |

## Repairs and retained failures

- Watchdog test fixtures allowed only five seconds for startup confirmation. Runtime diagnostics recorded confirmation-timeout exits. The same two-home test passed with a 30s fixture deadline. The repair keeps health, stall, replacement, and isolation assertions intact.
- The hand-clear test stopped the guard after delivery but before marker publication. It now waits for the persisted corrupt marker before stopping. The focused repaired case passed.
- The base runner passes its packing budget at 771798ms. This branch's increased watchdog timing weight pushed the maximum to 780808ms, above the unchanged 780000ms limit. Increasing portable serial shards from 27 to 28, with a matching CI matrix, brings the maximum to 753166ms. Job and packing limits are unchanged.
- Initial suite failures, the marker race, and driver deadline failures remain in their original logs. The first queue offload preparation was interrupted with exit 143 and replaced by local-only queue admission. The first real timing attempt was stopped by a driver deadline. A healthy comparison home's cleanup exceeded the driver's initial 12s allowance; the rerun completed gracefully within a 60s allowance. The tested backoff TERM assertion remained below five seconds.

Latest declined R1/R2/R3 decisions were preserved. No watchdog product logic was changed during this Test phase. No model interpretation, remote CI, publication, attestation reuse, push, PR, or merge claim is made here; the outer executor owns those phases and delivery receipts.

All live drivers reached teardown. Disposable lab homes were removed. Both final queued suites returned exit 0. The nested session-lock-ancestry and task-inbox suites each returned exit 0, with their real runner summary retained in `nested-runner-final.log`. Final checks found no owned product processes and no transient lab or probe paths. See `cleanup-and-exits.json`.

## Final commands

- Local-only machine queue: `bash tests/fm-monitor-watchdog.test.sh` and `bash tests/fm-test-run.test.sh` (final run: both exit 0).
- Focused `unacked`, `two-home`, `budget-healthy`, `budget-hand-clear-corrupt`, and all `budget-*` selectors, including retained failures and repaired reruns.
- `python3 live-driver.py`; `python3 live-driver-retry.py delays-exhaustion-hand-clear term-home-isolation`; `python3 live-driver-term.py term-home-isolation` (drivers are saved beside this report; final scenario results are in `scenarios-final.json`).
- `bash bin/fm-test-run.sh --check-coverage`, before and after repair, plus the base-revision control.
- Ruby YAML normalization of `.github/workflows/ci.yml`, compared with real `bash bin/fm-test-run.sh --list-lanes`.
- Final process, transient-path, exit-status and patch-hash receipts.
