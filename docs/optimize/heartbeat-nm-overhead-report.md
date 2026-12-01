# Optimization Report: `heartbeat-nm-overhead`

- **Branch:** `optimize/heartbeat-nm-overhead` (base `2c775cd6`, final code commit `87ed3d49`)
- **Worktree:** `C:\Users\Administrator\orca\workspaces\firstmate\fm-ce-optimize-hb`
- **Spec:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/spec.yaml`
- **Experiment log:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/experiment-log.yaml`
- **Stopping reason:** `max_iterations` reached (`4 / 4`)

## 1. Overall Result

> **Confirmation status:** Each kept step (`245a6cf2` and `87ed3d49`) cleared its 5-repeat `decide.mjs` confirmation against its predecessor, **but the end-to-end paired confirmation (`2c775cd6` vs `87ed3d49` interleaved) is unconfirmed** because WSL returned `Wsl/Service/WSAETIMEDOUT` when attempting the final confirmation run (WSL `/tmp` tmpfs was saturated at 99–100% by a concurrent worker's recursive copy under `~/firstmate/data/fm-m4-watchers/scratch/fm-mh-bench.20jWCx/`). Figures below are from the persisted CP-1 baseline and Iteration 3 5-repeat confirmation.

| Required Objective | Baseline (`2c775cd6`, 5-run med) | Final (`87ed3d49`, 5-run med, unconfirmed paired) | Delta | % Change | Target | Status |
|---|---:|---:|---:|---:|---:|---|
| `heartbeat_cpu_seconds` (primary) | `9.80 s` | `8.63 s` | `-1.17 s` | `-11.9%` | `<= 4.50 s` | Not yet met |
| `heartbeat_wall_seconds` | `10.78 s` | `8.46 s` | `-2.32 s` | `-21.5%` | `<= 5.50 s` | Not yet met |
| `nm_calls` | `23` | `2` | `-21` | `-91.3%` | `<= 8` (0 reg) | **Met** |

Supporting diagnostics (medians, baseline -> Iter 3):
- `nm_wall_seconds`: `4.81 s` -> `1.08 s` (`-77.6%`)
- `snapshot_wall_seconds`: `1.81 s` -> `1.06 s` (`-41.4%`)
- `snapshot_cpu_seconds`: `4.24 s` -> `3.43 s` (`-19.1%`)
- `heartbeat_sys_seconds`: `4.29 s` -> `3.25 s` (`-24.2%`)
- `nm_daemon_status_calls`: `1` -> `1`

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
- **End-to-end confirmation:** Original-to-final paired confirmation (`2c775cd6` vs `87ed3d49`) could not complete due to `Wsl/Service/WSAETIMEDOUT`; re-run once WSL is responsive and `/tmp` tmpfs is cleared.
- **Holdout & per-case regressions:** No holdout was configured (selection and reporting shared one scratch copy of the live 5-task home). `measurement.per_case` was not configured (`unrecorded`).
- **Correctness checks passed on `87ed3d49`:**
  - `bin/fm-lint.sh --fast bin/fm-heartbeat.sh bin/fm-fleet-snapshot.sh bin/fm-crew-state.sh bin/fm-backend.sh` (exit `0`)
  - `tests/fm-fleet-snapshot-view.test.sh` (full suite)
  - `tests/fm-heartbeat.test.sh` (17 core cases covering schema, `no-mistakes` parsing/selection, bounded reads, single daemon probe, cheap local reads, lean git bound, derived context, weekly allowance)
  - `tests/fm-crew-state.test.sh` (8 core cases covering captured inventory replay, shared daemon override, and read-only SQLite status-snapshot fail-closed guards)
  - `schema_equivalent == 1` and `heartbeat_exit_ok == 1` across all 5 confirmation repeats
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
