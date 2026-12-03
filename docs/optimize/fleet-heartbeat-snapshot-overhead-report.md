# Fleet Heartbeat and Snapshot Optimization Report

This report records the measured optimization of `bin/fm-heartbeat.sh`, `bin/fm-fleet-snapshot.sh`, and `bin/fm-crew-state.sh` executed on branch `optimize/fleet-heartbeat-snapshot-overhead-run` from original baseline `1534f227869e95d60c2136bcfa8587008d20ae84` through confirmed optimization commit `80d3a88690e95987843a57127d039e62111afc43` and post-review hardening commit `36131bed`.
All measurements were produced with the hermetic harness at [tools/eval/run-measure.sh](../../tools/eval/run-measure.sh) and [tools/eval/measure_heartbeat_snapshot.py](../../tools/eval/measure_heartbeat_snapshot.py) with zero new dependencies (`dependencies.approved: []`).

## Overall Result

### Primary Workload (`--workload primary`, 5-sample median, `relative_threshold: 0.05`)

| Metric | Baseline Median (`1534f227`) | Baseline Mean (CV) | Confirmed Median (`80d3a886`) | Confirmed Mean (CV) | Absolute Delta | Relative Change | Decision Verdict |
|---|---:|---:|---:|---:|---:|---:|---|
| `heartbeat_cpu_seconds` (primary, required) | 8.8634 s | 8.9678 s (3.22%) | 2.4808 s | 2.5134 s (2.36%) | -6.3826 s | -72.01% | improved (cleared 5% bound) |
| `heartbeat_wall_seconds` (required) | 3.7500 s | 3.7834 s (2.12%) | 1.1106 s | 1.1145 s (1.62%) | -2.6394 s | -70.38% | improved (cleared 5% bound) |
| `snapshot_cpu_seconds` (diagnostic) | 5.5829 s | 5.7286 s (5.87%) | 1.2843 s | 1.2824 s (1.34%) | -4.2986 s | -77.00% | diagnostic |
| `snapshot_wall_seconds` (diagnostic) | 0.9545 s | 0.9676 s (6.04%) | 0.5243 s | 0.5266 s (1.13%) | -0.4302 s | -45.07% | diagnostic |
| `crew_state_cpu_seconds` (1 task, diagnostic) | 0.3470 s | 0.3576 s (9.06%) | 0.1452 s | 0.1471 s (2.85%) | -0.2018 s | -58.16% | diagnostic |
| `crew_state_wall_seconds` (1 task, diagnostic) | 0.2869 s | n/a | 0.1374 s | 0.1371 s (2.28%) | -0.1495 s | -52.11% | diagnostic |
| `harness_total_wall_seconds` (diagnostic) | 10.8574 s | 10.8672 s (2.15%) | 7.6719 s | 7.6883 s (1.16%) | -3.1855 s | -29.34% | diagnostic |

Post-review sanity verification on `36131bed` measured `heartbeat_cpu_seconds = 2.3911 s`, `heartbeat_wall_seconds = 1.0070 s`, `snapshot_cpu_seconds = 1.2876 s`, and `crew_state_cpu_seconds = 0.1433 s` with 83/83 primary checks passing.
External subprocess executions per `bin/fm-heartbeat.sh --write` dropped from 1,438 to 319 (-77.8%), including `jq` from 368 to 13 (-96.5%), `cp` from 24 to 0 (-100%), `cut` from 48 to 0 (-100%), `tail` from 114 to 4 (-96.5%), `sed` from 128 to 16 (-87.5%), `head` from 113 to 18 (-84.1%), `grep` from 100 to 18 (-82.0%), `stat` from 49 to 13 (-73.5%), `git` from 90 to 46 (-48.9%), and `timeout` from 91 to 46 (-49.5%).

### Held-Out Result and Regressions (`--workload holdout --full-regression`, 1 sample)

| Metric | Baseline (`1534f227`) | Confirmed (`80d3a886`) | Absolute Delta | Relative Change | Holdout Verdict |
|---|---:|---:|---:|---:|---|
| `heartbeat_cpu_seconds` (primary, required) | 9.1637 s | 2.4494 s | -6.7143 s | -73.27% | improved (`agrees: true`) |
| `heartbeat_wall_seconds` (required) | 4.7700 s | 1.3836 s | -3.3864 s | -70.99% | improved (`agrees: true`) |
| `snapshot_cpu_seconds` (diagnostic) | 5.9826 s | 1.3777 s | -4.6049 s | -76.97% | diagnostic |
| `snapshot_wall_seconds` (diagnostic) | 1.7384 s | 0.7970 s | -0.9414 s | -54.15% | diagnostic |
| `crew_state_cpu_seconds` (1 task, diagnostic) | 0.5519 s | 0.1801 s | -0.3718 s | -67.37% | diagnostic |
| `harness_total_wall_seconds` (diagnostic) | 219.6474 s | 169.8 s | -49.8 s | -22.7% | diagnostic |

The held-out per-case regression list is empty (`regressions: []`) across all 64 holdout and full-regression checks.
Official holdout passed 64/64 twice in a row on `80d3a886` across both eco clock (`5.1063 s` CPU / `2.8247 s` wall in `198.6 s`) and boost clock (`2.4494 s` CPU / `1.3836 s` wall in `169.8 s`).

## Opportunity to Result Mapping

| Retained Commit | Standalone Comparison & Workload | Original Forecast | Measured Before -> After | Forecast Supported |
|---|---|---|---|---|
| `9ed231a5` (Iter 2, `bin/fm-crew-state.sh` + `bin/fm-fleet-snapshot.sh`) | `1534f227` -> `9ed231a5` on primary (5 samples) and holdout (1 sample) | Primary CPU -2.5 s to -4.0 s (-28% to -45%), wall -0.3 s to -0.6 s | Primary CPU 8.8634 s -> 5.5086 s (-3.3548 s, -37.85%); wall 3.7500 s -> 3.6850 s (-0.0650 s, -1.73%); holdout CPU -50.65%, wall -31.42% | Supported on CPU; wall gain required enrichment parallelism in Iter 3 |
| `a041fb1e` (Iter 3, `bin/fm-heartbeat.sh`) | `9ed231a5` -> `a041fb1e` on primary (5 samples) and holdout (1 sample) | Primary CPU -1.5 s to -2.2 s (-27% to -40%), wall -1.8 s to -2.5 s (-49% to -68%) | Primary CPU 5.5086 s -> 3.8666 s (-1.6420 s, -29.81%); wall 3.6850 s -> 1.5073 s (-2.1777 s, -59.10%); holdout CPU -26.41%, wall -50.91% | Supported on both objectives |
| `80d3a886` (Iter 9, all 3 scripts) | `a041fb1e` -> `80d3a886` on interleaved 5-pair eco primary, 5-sample boost primary, and holdout | Primary CPU -25% to -35%, wall -10% to -25%, zero daemon-probe lock races | Interleaved eco primary CPU 7.9754 s -> 5.4798 s (-31.29%), wall 2.6737 s -> 2.3190 s (-13.27%); boost primary CPU 3.8666 s -> 2.4808 s (-35.84%), wall 1.5073 s -> 1.1106 s (-26.32%); holdout CPU -26.40% (-17.11% contemporaneous boost) | Supported on all pairings and 10/10 lock stress test |

### Summary of Retained Changes

1. `bin/fm-crew-state.sh` (`9ed231a5`, `80d3a886`, `36131bed`): added in-process `FM_CREW_STATE_LIB_ONLY=1` / `fm_crew_state_main()` library mode with guarded single-load library sourcing, lazy `fm-pr-lib.sh` and `fm-dod-lib.sh` loading, single-pass pure-bash `.meta` and `.git/HEAD` readers, lazy `status_current_line` loading, pure-bash TOON helpers, combined single-watchdog `pane_probe_and_capture`, and pass-scoped `runs_on_current_branch == 0` sharing (`FM_CREW_STATE_NM_ABSENT_OVERRIDE`).
2. `bin/fm-fleet-snapshot.sh` (`9ed231a5`, `80d3a886`, `36131bed`): added in-process `fm-crew-state.sh` sourcing with stub fallback, upfront `fm_backend_source tmux` pre-sourcing before worker forks, zero-fork `.meta` and non-secondmate `.status` capture, Bash 5.1+ `wait -n -p` worker reaping, deduplicated `snapshot_endpoint_probe` on in-process `source=pane`, guarded `status_open_decisions`, zero-`jq` `.cs` handoff, single NUL-delimited `jq` task-row assembly, pure-bash `scout_report_nul_lines`, inlined `main_inventory` and `secondmate_landed`, empty-secondmate fast path, and overlapped `fm-contributions.sh`.
3. `bin/fm-heartbeat.sh` (`a041fb1e`, `80d3a886`, `36131bed`): pre-sourced `tmux` before guarded `fm-session-lock-lib.sh`, platform-cached `stat` and `date`, merged schema validation and task extraction, single NUL-delimited fleet row assembly and publish `jq`, pure-bash small-transcript read with deferred JSONL parsing, `git symbolic-ref` plus batched `git for-each-ref`, pass-scoped `nm-absent-branches` reuse, single-walk primary writer identity, builtin-verified zero-fork `ready-pr-discovery` fast path, combined `heartbeat_task_pane_read` watchdog, `FM_HEARTBEAT_CONCURRENCY=4` with deadline/signal handling, overlapped post-snapshot reads, and kernel-atomic Bash `set -C` (`O_CREAT|O_EXCL`) daemon-probe locking with subshell exit/signal cleanup.

## Platform Discovery: `uutils coreutils 0.10.0` `mkdir` Lock Race

During Continue Round 2 (Iteration 8), `test_one_daemon_probe_and_snapshot_run_reuse` failed intermittently (63/64) under concurrent heartbeat task workers.
Instrumented tracing on WSL Ubuntu 26.04 (`/usr/bin/mkdir -> ../lib/cargo/bin/coreutils/mkdir`, `mkdir (uutils coreutils) 0.10.0`) captured two concurrent workers receiving `mkdir rc=0` on the same `tmpfs` path 0.128 ms apart.
A controlled 100-trial reproducer on `tmpfs` measured 50/100 dual-success collisions with `uutils` `mkdir` versus 0/100 collisions with Bash's built-in `(set -C; : > "$lock")` (`O_CREAT|O_EXCL`).
Replacing `mkdir`/`rmdir` in `heartbeat_nm_daemon_answer()` with `(set -C; : > "$lock")` inside a signal-trapped subshell eliminated the race with zero external forks, passing 10/10 consecutive stress runs and full verification.

## Evidence Quality and Verification

All reported gains cleared the 5% relative threshold (`relative_threshold: 0.05`) under `decide.mjs` across 5-sample primary measurements (final CV 2.36% CPU, 1.62% wall) and held-out verification (`holdout.agrees: true`).
Dynamic AMD Ryzen P-state clock scaling (~1.5x to 1.9x shift under thermal/power transitions) was observed during Continue Round 2 and mitigated by interleaved paired measurements alongside boost-clock confirmation.

Pre-merge verification executed on WSL Ubuntu 26.04 against the merged branch (`origin/main` + `36131bed`):

- `bash bin/fm-lint.sh bin/fm-heartbeat.sh bin/fm-fleet-snapshot.sh bin/fm-crew-state.sh tools/eval/run-measure.sh`: passed with pinned ShellCheck 0.11.0 full extended analysis (`LINT_RC=0`).
- `bash tests/fm-fleet-snapshot-view.test.sh`: 19/19 passed (`FM_TEST_COMPLETE`).
- `bash tests/fm-fleet-snapshot-contribution-input.test.sh`: passed.
- `bash tests/fm-heartbeat.test.sh`: full suite passed (including watcher-loop sleep/polling/throttle, AC-14, TERM, and SIGKILL tests).
- `bash tests/fm-crew-state.test.sh`: full suite passed on a clean LF git archive.
- `bash bin/fm-doc-audience-check.sh`: passed.

Two constraints discovered by reverts during optimization were not initially covered by the primary harness alone: literal `jq` substring matching in `tests/fm-fleet-snapshot-contribution-input.test.sh` (added to the harness in Iter 6) and `git symbolic-ref` stub matching in `tests/fm-heartbeat.test.sh` (verified by holdout and full suite).

## Remaining Opportunity

Of the 319 external executions remaining per `bin/fm-heartbeat.sh --write`, most now sit outside the three files in this run's mutable scope:

1. Immutable helper libraries sourced on every pass (`bin/fm-session-lock-lib.sh` ancestry walk with `ps`/`basename`/`grep`, `bin/fm-nm-run-lib.sh` TOON `sed`/`head`/`awk` helpers, and `bin/fm-contributions.sh` when no contribution rows exist).
2. Raw `mkdir "$lock"` lock sites across other `bin/` scripts (8 scripts including `bin/fm-captain-nudge.sh`, `bin/fm-hung-ladder.sh`, `bin/fm-merge-review.sh`, `bin/fm-orca-cli-cache.sh`, `bin/fm-pstack-verify-hook.sh`, `bin/fm-resume-doorbell.sh`, `bin/fm-test-queue.sh`, and `bin/fm-test-queue-remote.sh`) that are exposed to the same Ubuntu 26.04 `uutils` `mkdir` race.
3. Hot-path sibling entrypoints (`bin/fm-wake-drain.sh` and `bin/fm-session-start.sh`) that are outside this spec's scope.

Further optimization of `bin/fm-heartbeat.sh`, `bin/fm-fleet-snapshot.sh`, and `bin/fm-crew-state.sh` alone has diminishing returns without widening scope to those shared libraries.

## Run Accounting

- Stopping reason: targeted Continue Round 3 goal achieved and confirmed at `80d3a886`, followed by full pre-merge verification and code-review hardening at `36131bed`.
- Total iterations: 9 (Round 1: 4, Round 2: 4, Round 3: 1).
- Outcome counts: Kept: 3, Reverted: 2, Degenerate: 3, Timeouts: 1, Inconclusive: 0, Not selected: 0, Censored: 0, Deferred: 0, Errors: 0.
- Active duration: approximately 122 minutes across 3 rounds (`active_seconds: 7340`).
- Judge cost: $0 (`metric.primary.type: hard`).
- Whole-run LLM spend: not reported by host runtime (uncapped estimate).
- Private experiment ledger path: `.context/compound-engineering/ce-optimize/fleet-heartbeat-snapshot-overhead/experiment-log.yaml`.
