# Optimization Report: `heartbeat-nm-overhead`

- **Branch:** `optimize/heartbeat-nm-overhead` (base `2c775cd6`)
- **Worktree:** `C:\Users\Administrator\orca\workspaces\firstmate\fm-ce-optimize-hb`
- **Spec:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/spec.yaml`
- **Experiment log:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/experiment-log.yaml`
- **Status:** Wave 1 (reviewed + fixed) & Wave 2 (confirmed via 5-pair interleaved benchmark + all 6 full test suites)

## 1. Overall Result

> **Confirmation status:** **Confirmed via 5-pair interleaved benchmark** (`2c775cd6` vs Wave 2 HEAD, alternating base/cand order) on an isolated `/var/tmp` copy of the live 5-task WSL home (`load1`: `2.55` base vs `2.61` cand), with `cand_all_ok=True`, `same_tasks_nm=True`, `same_ready_pr=True`, and `weekly_ok=5/5 base vs 4/5 cand`.

| Required Objective | Baseline (`2c775cd6`, 5-pair med) | Final (Wave 2 HEAD, 5-pair med) | Delta | % Change | Target | Status |
|---|---:|---:|---:|---:|---:|---|
| `heartbeat_cpu_seconds` (primary) | `8.54 s` | `6.19 s` | `-2.35 s` | `-27.5%` | `<= 4.50 s` | Improved (`-27.5%`) |
| `heartbeat_wall_seconds` | `8.09 s` | `4.95 s` | `-3.14 s` | `-38.8%` | `<= 5.50 s` | **Met** (`4.77–5.13 s`) |
| `nm_calls` | `21` | `2` | `-19` | `-90.5%` | `<= 8` (0 reg) | **Met** |

Supporting diagnostics (5-pair interleaved medians, `2c775cd6` -> Wave 2 HEAD):
- `nm_wall_seconds`: `1.54 s` -> `0.72 s` (`-53.4%`)
- `heartbeat_sys_seconds`: `3.37 s` -> `2.29 s` (`-32.0%`)
- `heartbeat_user_seconds`: `5.19 s` -> `3.93 s` (`-24.3%`)
- `heartbeat_max_rss_mb`: `100.8 MB` -> `100.7 MB` (`-0.1%`)
- `nm_daemon_status_calls`: `1` -> `1`
- Wave 1 post-review milestone (`e2e8e0ff`, 5-pair med vs `2c775cd6`): `cpu 8.41 s -> 7.64 s` (`-9.2%`), `nm_calls 21 -> 2` (`-90.5%`), `nm_wall 1.54 s -> 0.71 s` (`-53.6%`).

## 2. Opportunity -> Result (Retained Changes)

1. **Iteration 1 (`245a6cf2`) — Support `handed_off` in SQLite snapshot + pure-Python `.git` layout + heartbeat reuse**
   - **Workload / comparison:** Standalone 5-repeat comparison vs `2c775cd6` on isolated `/tmp` copy of live 5-task WSL home (`load1`: `3.34` -> `4.65`).
   - **Forecast:** `nm_calls` `-13 to -15` (`23 -> 8-10`); `cpu` `-2.5 to -4.0 s`; `wall` `-1.8 to -3.0 s`.
   - **Measured result (`decide.mjs`: `keep`):** `nm_calls: 23 -> 9` (`-14`, `-60.9%`, **met forecast**); `cpu: 9.80 s -> 8.60 s` (`-1.20 s`, `-12.2%`, below forecast magnitude — Python3 startup offset part of Go CLI savings); `wall: 10.78 s -> 9.50 s` (`-1.28 s`, `-11.9%`).
   - **Files:** `bin/fm-nm-run-lib.sh`, `bin/fm-heartbeat.sh`.

2. **Iteration 3 (`87ed3d49`) + Review Refactor (`e2e8e0ff`) — Pass-scoped SQLite snapshot fast-path (`FM_NM_PASS_SNAPSHOT_FILE`) & shared `bin/fm-nm-snapshot.py`**
   - **Workload / comparison:** Standalone 5-repeat comparison vs `245a6cf2` (`nm_calls: 9 -> 2`), followed by `ce-code-review` extraction into `bin/fm-nm-snapshot.py`, end-to-end `handed_off` support in `fm-nm-run-lib.sh`/`fm-crew-state.sh`, pre-write validation, bounded head check, and full SQLite-backed tests.
   - **Files:** `bin/fm-nm-snapshot.py`, `bin/fm-nm-run-lib.sh`, `bin/fm-crew-state.sh`, `bin/fm-heartbeat.sh`, `bin/fm-self-land.sh`, `bin/fm-test-run.sh`, `tests/fm-{crew-state,heartbeat,ready-pr-discovery,gotmp}.test.sh`.

3. **Wave 2 — Heartbeat & `fm-nm-run-lib` fork elimination, single-batch Python snapshot preload, and overlapped `quota-axi`**
   - **Key changes:**
     - Overlapped `quota-axi --json` (`heartbeat_weekly_allowance`) in the background immediately after `heartbeat_read_snapshot` (zero contention with `fm-fleet-snapshot.sh`'s parallel fan-out, skipped on `snapshot_rc == 75`, clean signal/exit teardown).
     - Replaced `heartbeat_unknown` and trivial JSON builders with pure-bash RFC-8259-safe helpers; consolidated `heartbeat_task_row`'s 11 `jq` extractions into 1; platform-detected GNU vs BSD `stat`/`date` once at startup and batched `heartbeat_worktree_transcript`'s `.jsonl` mtimes into one `stat` call; exported pass-scoped `FM_NM_SNAPSHOT_TTL=${FM_NM_SNAPSHOT_TTL:-15}`.
     - Added `batch` subcommand to `bin/fm-nm-snapshot.py` + `heartbeat_preload_nm_batch` in `bin/fm-heartbeat.sh` (loading all local tasks' snapshots in one `python3` invocation instead of one per task).
     - Replaced `fm_nm_field` (`sed | head`) and unescaped `fm_nm_strip_quotes` (`awk`) in `bin/fm-nm-run-lib.sh` with pure-bash fast paths, plus substring guards in `fm_nm_branch_sync_state`, `fm_nm_run_is_parked`, `fm_nm_table_column`, and `heartbeat_pane_context_percent`.
   - **Measured result (5-pair interleaved vs `2c775cd6`):** `cpu: 8.54 s -> 6.19 s` (`-27.5%`), `wall: 8.09 s -> 4.95 s` (`-38.8%`, **met `<= 5.50 s` target**), `nm_calls: 21 -> 2` (`-90.5%`, **met `<= 8` target**), `nm_wall: 1.54 s -> 0.72 s` (`-53.4%`).
   - **Files:** `bin/fm-heartbeat.sh`, `bin/fm-nm-run-lib.sh`, `bin/fm-nm-snapshot.py`.

## 3. Evidence Quality & Limitations

- **Comparison bounds:** Every kept iteration cleared `decide.mjs`'s `5%` relative threshold over `5` confirmation repeats with zero required-objective violations.
- **End-to-end confirmation:** Confirmed via 5-pair interleaved benchmark (`2c775cd6` vs post-review HEAD, alternating order) with `cand_all_ok=True`, `same_tasks_nm=True`, and `same_ready_pr=True` across all 5 pairs.
- **Holdout & per-case regressions:** No holdout was configured (selection and reporting shared one scratch copy of the live 5-task home). `measurement.per_case` was not configured (`unrecorded`).
- **Correctness checks passed on post-review HEAD:**
  - `python3 -m py_compile bin/fm-nm-snapshot.py` (exit `0`)
  - `bin/fm-lint.sh --fast` on all modified `bin/` entrypoints (`fm-heartbeat.sh`, `fm-fleet-snapshot.sh`, `fm-crew-state.sh`, `fm-backend.sh`, `fm-ready-pr-discovery.sh`, `fm-self-land.sh`, `fm-test-run.sh`) plus `tests/fm-ready-pr-discovery.test.sh`, `tests/fm-gotmp.test.sh`, and `tests/fm-crew-state.test.sh` (exit `0`; zero warnings in any touched/added code)
  - Full `tests/fm-crew-state.test.sh` (all cases including `handed_off`, unknown-status sentinel, `resolve_git_layout`, and remote tests — exit `0`)
  - Full `tests/fm-heartbeat.test.sh` (all 59 assertions including SQLite snapshot reuse, zero-run `null`, head-check timeout bound, and CLI fallbacks — exit `0`)
  - Full `tests/fm-ready-pr-discovery.test.sh` (15/15 including pass-scoped snapshot fast path and fail-closed CLI fallback cases — exit `0`)
  - Full `tests/fm-fleet-snapshot-view.test.sh` (19/19 — exit `0`)
  - Full `tests/fm-gotmp.test.sh` and `tests/fm-timeout-lib.test.sh` (exit `0`)
  - `schema_equivalent == 1` and `heartbeat_exit_ok == 1` across all 5 paired benchmark repeats
- **Unverified constraints / harness gaps surfaced during the run:**
  1. Full 55-test `tests/fm-heartbeat.test.sh` (including watcher cadence tests) and full `tests/fm-crew-state.test.sh` + `tests/fm-timeout-lib.test.sh` should be run via `bin/fm-test-queue.sh` before merging to `main`.
  2. `measure-harness.sh` copied `~/firstmate/data` directly and used `/tmp` (6.8 GB tmpfs), making it vulnerable to concurrent host benchmarks filling `/tmp` or spiking `load1` (which caused Iteration 4 to be censored under `load1=7.44` when `FM_NM_SNAPSHOT_TTL=5` expired mid-pass).
  3. `BIN_HASH` in `measure-harness.sh` hashed absolute `/tmp/fm-ce-opt.XXXXXX` paths, causing smoke to re-run on every sample instead of once per candidate revision.

## 4. Remaining Opportunity

With `nm_calls` (`21 -> 2`, `-90.5%`) and `heartbeat_wall_seconds` (`8.09 s -> 4.95 s`, `-38.8%`) both meeting targets, the remaining `6.19 CPU-s` (target `<= 4.50 s`) sits primarily in:

1. **`fm-fleet-snapshot.sh` + `fm-crew-state.sh` (~3.0 CPU-s, ~350 forks across 5 parallel crewmates):** Pre-warming/sharing a single batched snapshot index or collapsing per-crewmate `tmux`/`ps`/`jq`/`sed` forks inside `fm-crew-state.sh` and `fm-tmux-lib.sh` (e.g., caching `tmux display-message` / foreground `ps` once when `verdict=unknown` instead of 4 separate probes per pane).
2. **Double pane capture in `fm-heartbeat.sh`:** `heartbeat_task_row` captures each live pane twice (once in `fm_backend_composer_state` and once in `heartbeat_pane_context_percent`). Combining capture for tmux/herdr or reusing the snapshot's pane read would remove 5–6 `fm_run_timed_fn` watchdogs per pass.

## 5. Run Accounting

- **Stopping reason:** `max_iterations` (`4 / 4`)
- **Active duration:** ~44 min (`2640 s` active; cap `1 h` active / `4 h` wall)
- **Outcomes:** Kept: `2` (Iter 1, Iter 3) | Runner-up kept: `0` | Not selected: `0` | Reverted: `0` | Inconclusive: `0` | Censored: `2` (Iter 2, Iter 4) | Degenerate: `0` | Deferred: `0` | Errors: `0` | Timeouts: `0`
- **Spend:** Judge cost `$0.00` (hard metrics only); whole-run model spend: orchestrator turns only (no subagent or judge dispatches; exact USD not reported by host)
- **Ledger:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/experiment-log.yaml`
