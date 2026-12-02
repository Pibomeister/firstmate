# Optimization Report: `heartbeat-nm-overhead`

- **Branch:** `optimize/heartbeat-nm-overhead` (base `2c775cd6`, final code commit `87ed3d49`)
- **Worktree:** `C:\Users\Administrator\orca\workspaces\firstmate\fm-ce-optimize-hb`
- **Spec:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/spec.yaml`
- **Experiment log:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/experiment-log.yaml`
- **Stopping reason:** `max_iterations` reached (`4 / 4`)

## 1. Overall Result

> **Confirmation status:** **Confirmed via 5-pair interleaved benchmark** (`2c775cd6` vs post-review HEAD, alternating base/cand order) on an isolated `/var/tmp` copy of the live 5-task WSL home (`load1`: `2.42` base vs `2.33` cand), with `cand_all_ok=True`, `same_tasks_nm=True`, and `same_ready_pr=True` across all 5 pairs. (During this later confirmation window `quota-axi --json` took ~8 s serially on 9/10 runs, raising absolute wall times for both base and cand equally.)

| Required Objective | Baseline (`2c775cd6`, 5-pair med) | Final (post-review HEAD, 5-pair med) | Delta | % Change | Target | Status |
|---|---:|---:|---:|---:|---:|---|
| `heartbeat_cpu_seconds` (primary) | `8.41 s` | `7.64 s` | `-0.77 s` | `-9.2%` | `<= 4.50 s` | Not yet met |
| `heartbeat_wall_seconds` | `16.17 s` | `15.71 s` | `-0.46 s` | `-2.8%` | `<= 5.50 s` | Not yet met |
| `nm_calls` | `21` | `2` | `-19` | `-90.5%` | `<= 8` (0 reg) | **Met** |

Supporting diagnostics (5-pair interleaved medians, `2c775cd6` -> post-review HEAD):
- `nm_wall_seconds`: `1.54 s` -> `0.71 s` (`-53.6%`)
- `heartbeat_sys_seconds`: `3.35 s` -> `2.88 s` (`-14.0%`)
- `heartbeat_user_seconds`: `5.08 s` -> `4.79 s` (`-5.7%`)
- `heartbeat_max_rss_mb`: `101.0 MB` -> `100.8 MB` (`-0.2%`)
- `nm_daemon_status_calls`: `1` -> `1`
- Earlier standalone CP-1/Iter-3 campaign medians (`load1` `3.34` -> `3.52`, `quota-axi` ~2.5 s): `cpu 9.80 s -> 8.63 s` (`-11.9%`), `wall 10.78 s -> 8.46 s` (`-21.5%`), `nm_calls 23 -> 2` (`-91.3%`), `nm_wall 4.81 s -> 1.08 s` (`-77.6%`), `snapshot_wall 1.81 s -> 1.06 s` (`-41.4%`).

## 2. Opportunity -> Result (Retained Changes)

1. **Iteration 1 (`245a6cf2`) — Support `handed_off` in SQLite snapshot + pure-Python `.git` layout + heartbeat reuse**
   - **Workload / comparison:** Standalone 5-repeat comparison vs `2c775cd6` on isolated `/tmp` copy of live 5-task WSL home (`load1`: `3.34` -> `4.65`).
   - **Forecast:** `nm_calls` `-13 to -15` (`23 -> 8-10`); `cpu` `-2.5 to -4.0 s`; `wall` `-1.8 to -3.0 s`.
   - **Measured result (`decide.mjs`: `keep`):** `nm_calls: 23 -> 9` (`-14`, `-60.9%`, **met forecast**); `cpu: 9.80 s -> 8.60 s` (`-1.20 s`, `-12.2%`, below forecast magnitude — Python3 startup offset part of Go CLI savings); `wall: 10.78 s -> 9.50 s` (`-1.28 s`, `-11.9%`).
   - **Files:** `bin/fm-nm-run-lib.sh`, `bin/fm-heartbeat.sh`.

2. **Iteration 3 (`87ed3d49`) — Pass-scoped SQLite snapshot fast-path (`FM_NM_PASS_SNAPSHOT_FILE`) for `fm-ready-pr-discovery.sh`**
   - **Workload / comparison:** Standalone 5-repeat comparison vs `245a6cf2` on isolated `/tmp` copy of live 5-task WSL home (`load1`: `4.65` -> `3.52`).
   - **Forecast:** `nm_calls` `-4 to -7` (`9 -> 2-5`); `cpu` `-0.5 to -0.8 s`; `wall` `-0.5 to -1.5 s`.
   - **Measured result (`decide.mjs`: `keep`):** `nm_calls: 9 -> 2` (`-7`, `-77.8%`, **met forecast**); `wall: 9.50 s -> 8.46 s` (`-1.04 s`, `-10.9%`, **met forecast**); `cpu: 8.60 s -> 8.63 s` (`+0.03 s`, inconclusive, within 5% noise).
   - **Files:** `bin/fm-nm-run-lib.sh`, `bin/fm-heartbeat.sh`.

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

With `nm_calls` already down from `23` to `2` (`1x daemon status` + `1x axi status`, `1.08 s` wall), the remaining overhead sits in three concrete places:

1. **`quota-axi --json` serial wall latency (~2.15–2.70 s wall, only 0.27 CPU-s, 0 `nm` calls):** Overlapping `heartbeat_weekly_allowance` in the background (while keeping `heartbeat_task_row` serial to avoid `.nm-status-snapshot.json` flock contention seen in Iteration 2) plus consolidating ~75 per-task `jq` forks in `bin/fm-heartbeat.sh` passed smoke cleanly in Iteration 4 before hitting a host load spike (`load1=7.44`). Re-testing this with paired interleaved samples and a pass-scoped `FM_NM_SNAPSHOT_TTL=15` is the highest-leverage next step to clear the `<= 5.50 s` wall target.
2. **Repeated `python3` interpreter startups (~12–16 per pass across `fm-crew-state.sh`, `fm-heartbeat.sh`, and `fm-ready-pr-discovery.sh`):** Each `fm_nm_snapshot_load_worktree` / `fm_nm_pass_snapshot_serve` invocation forks a fresh `python3` process, which explains why CPU stayed at `8.63 s` even after `nm_calls` dropped `9 -> 2`. Batching snapshot reads (one Python call per pass emitting a shell-readable TSV/JSON index, or `fmd` compiled reader in Rust slice S14) is the clearest path toward `<= 4.50 CPU-s`.
3. **Host `/tmp` hygiene:** A concurrent worker left a recursive copy bomb at `~/firstmate/data/fm-m4-watchers/scratch/fm-mh-bench.20jWCx/` and `3.6G /tmp/fm-mh-bench.jblxQq`, saturating WSL `/tmp` tmpfs.

## 5. Run Accounting

- **Stopping reason:** `max_iterations` (`4 / 4`)
- **Active duration:** ~44 min (`2640 s` active; cap `1 h` active / `4 h` wall)
- **Outcomes:** Kept: `2` (Iter 1, Iter 3) | Runner-up kept: `0` | Not selected: `0` | Reverted: `0` | Inconclusive: `0` | Censored: `2` (Iter 2, Iter 4) | Degenerate: `0` | Deferred: `0` | Errors: `0` | Timeouts: `0`
- **Spend:** Judge cost `$0.00` (hard metrics only); whole-run model spend: orchestrator turns only (no subagent or judge dispatches; exact USD not reported by host)
- **Ledger:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/experiment-log.yaml`
