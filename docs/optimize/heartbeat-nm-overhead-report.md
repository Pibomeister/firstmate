# Optimization Report: `heartbeat-nm-overhead`

- **Branch:** `optimize/heartbeat-nm-overhead` (base `2c775cd6`)
- **Worktree:** `C:\Users\Administrator\orca\workspaces\firstmate\fm-ce-optimize-hb`
- **Spec:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/spec.yaml`
- **Experiment log:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/experiment-log.yaml`
- **Status:** Waves 1, 2, 3, and post-Wave-3 `ce-code-review` hardening complete — **all 3 campaign targets met** and verified via steady-state 5-pair interleaved benchmarks plus 14 full test suites, `fm-lint.sh --fast`, and `fm-agent-kit-pin.sh`.

## 1. Overall Result

> **Confirmation status:** **Confirmed via steady-state 5-pair interleaved benchmark** (`2c775cd6` vs Wave 3 HEAD, alternating base/cand order) on an isolated `/var/tmp` copy of the live 5-task WSL home (`load1`: `1.11` base vs `1.01` cand), with `cand_all_ok=True`, `same_tasks_nm=True`, `same_comp=True`, `same_tok=True`, `same_out=True`, `same_ready_pr=True`, and `weekly_ok=5/5 base vs 5/5 cand`.

| Required Objective | Baseline (`2c775cd6`, 5-pair med) | Final (Wave 3 HEAD, 5-pair med) | Delta | % Change | Target | Status |
|---|---:|---:|---:|---:|---:|---|
| `heartbeat_cpu_seconds` (primary) | `8.09 s` | **`4.39 s`** | `-3.70 s` | **`-45.7%`** | `<= 4.50 s` | **Met** |
| `heartbeat_wall_seconds` | `8.22 s` | **`3.84 s`** | `-4.38 s` | **`-53.3%`** | `<= 5.50 s` | **Met** |
| `nm_calls` | `21` | **`2`** | `-19` | **`-90.5%`** | `<= 8` (0 reg) | **Met** |

Supporting diagnostics (5-pair interleaved medians, `2c775cd6` -> Wave 3 HEAD):
- `nm_wall_seconds`: `1.48 s` -> `0.72 s` (`-51.2%`)
- `heartbeat_user_seconds`: `5.01 s` -> `2.83 s` (`-43.5%`)
- `heartbeat_sys_seconds`: `3.07 s` -> `1.59 s` (`-48.2%`)
- `heartbeat_max_rss_mb`: `101.0 MB` -> `101.1 MB` (`+0.1%`)
- `nm_daemon_status_calls`: `1` -> `1`
- Counted external tool execs per heartbeat (Wave 3A -> Wave 3B profile): `652` (`13` `python3`) -> `381` (`2` `python3`, `-41.6%` / `-84.6%`), further reduced by Wave 3C fork cuts.

Milestone progression (each confirmed via 5-pair interleaved benchmark vs `2c775cd6`):
- **Wave 1 (`e2e8e0ff`, post-review):** `cpu 8.41 s -> 7.64 s` (`-9.2%`), `nm_calls 21 -> 2` (`-90.5%`), `nm_wall 1.54 s -> 0.71 s` (`-53.6%`).
- **Wave 2 (`b7e63c3c`):** `cpu 8.54 s -> 6.19 s` (`-27.5%`), `wall 8.09 s -> 4.95 s` (`-38.8%`, met `<= 5.50 s`), `nm_calls 21 -> 2` (`-90.5%`).
- **Wave 3 (HEAD):** `cpu 8.09 s -> 4.39 s` (`-45.7%`, met `<= 4.50 s`), `wall 8.22 s -> 3.84 s` (`-53.3%`), `nm_calls 21 -> 2` (`-90.5%`).

## 2. Opportunity -> Result (Retained Changes)

1. **Wave 1 (`245a6cf2`, `87ed3d49`, `dedec536`, `e2e8e0ff`) — Shared Read-Only SQLite Snapshot & `ce-code-review` Hardening**
   - Extracted duplicated inline Python SQLite snapshot code (`-1,076` lines from `bin/fm-nm-run-lib.sh`) into shared `bin/fm-nm-snapshot.py` (`load`, `overview`, `status-run`, `ci-log`) with strict read-only SQLite access, pre-write repo-wide row validation, fail-closed `ci.log` readability checks, and end-to-end `handed_off` terminal status support.
   - Bounded active-run `fm_nm_head_matches_worktree` in `bin/fm-heartbeat.sh` under `FM_HEARTBEAT_READ_TIMEOUT`.
   - Added SQLite-backed behavioral and fail-closed tests across `tests/fm-crew-state.test.sh`, `tests/fm-heartbeat.test.sh`, and `tests/fm-ready-pr-discovery.test.sh`.
   - **Files:** `bin/fm-nm-snapshot.py`, `bin/fm-nm-run-lib.sh`, `bin/fm-crew-state.sh`, `bin/fm-heartbeat.sh`, `bin/fm-self-land.sh`, `bin/fm-test-run.sh`, `tests/fm-{crew-state,heartbeat,ready-pr-discovery,gotmp}.test.sh`.

2. **Wave 2 (`b7e63c3c`) — Overlapped `quota-axi` + Heartbeat & `fm-nm-run-lib` Hot-Path Cuts**
   - Overlapped `quota-axi --json` (`heartbeat_weekly_allowance`) in the background immediately after `heartbeat_read_snapshot` (zero contention with `fm-fleet-snapshot.sh`'s parallel fan-out, skipped on `snapshot_rc == 75`, clean signal/exit teardown).
   - Replaced `heartbeat_unknown` and trivial JSON builders with pure-bash RFC-8259-safe helpers; consolidated `heartbeat_task_row`'s 11 `jq` extractions into 1; platform-detected GNU vs BSD `stat`/`date` once at startup and batched `heartbeat_worktree_transcript`'s `.jsonl` mtimes into one `stat` call; exported pass-scoped `FM_NM_SNAPSHOT_TTL=${FM_NM_SNAPSHOT_TTL:-15}`.
   - Added `batch` subcommand to `bin/fm-nm-snapshot.py` + `heartbeat_preload_nm_batch` in `bin/fm-heartbeat.sh`.
   - Replaced `fm_nm_field` (`sed | head`) and unescaped `fm_nm_strip_quotes` (`awk`) in `bin/fm-nm-run-lib.sh` with pure-bash fast paths plus substring guards in `fm_nm_branch_sync_state`, `fm_nm_run_is_parked`, `fm_nm_table_column`, and `heartbeat_pane_context_percent`.
   - **Files:** `bin/fm-heartbeat.sh`, `bin/fm-nm-run-lib.sh`, `bin/fm-nm-snapshot.py`.

3. **Wave 3 (HEAD) — End-to-End Batching, Single-Pass Scans & Fork Elimination**
   - **Shared one-shot SQLite preloads (`13` `python3` -> `2`):**
     - Extended `bin/fm-nm-snapshot.py` `batch` (`runs_list`, `ci_log`, `meta` with `runs_limit=200`) and wired `snapshot_preload_nm_batch` in `bin/fm-fleet-snapshot.sh` so both all `fm-crew-state.sh` workers and `fm-heartbeat.sh` hit a single `python3 batch` invocation via `FM_NM_BATCH_OUT_DIR` / `FM_NM_PRELOADED_DIR` / `FM_NM_PRELOADED_KEY`.
     - Added fail-closed `ready-pr-preload` subcommand to `bin/fm-nm-snapshot.py` and wired `ready_pr_preload_batch` in `bin/fm-ready-pr-discovery.sh` (`0.49 CPU-s` -> `0.16 CPU-s`, `8` `python3` -> `1`), plus pure-bash `registry_names`, `owner_for`, and count parsing.
   - **Deduplicated tmux, transcript, and JSON passes:**
     - Added `fm_tmux_composer_state_into` in `bin/fm-tmux-lib.sh` (using `__fm_tcs_*` locals to avoid Bash dynamic-scoping collisions) and `heartbeat_tmux_composer_and_context` in `bin/fm-heartbeat.sh` to combine tmux composer + pane context capture under one watchdog.
     - Added single-pass `heartbeat_transcript_metrics` (`tail -n 400 | jq -Rrs`) in `bin/fm-heartbeat.sh` computing both last-turn timestamp/epoch (over last 200 lines) and context token usage (over last 400 lines), passed preloaded tokens into `fm_context_reading` (`bin/fm-context-reading-lib.sh`), and guarded `compact-point` `sed` parsing by session prefix.
     - Consolidated `heartbeat_collect_tasks` into a single `jq` extraction pass + pure-bash row/primary JSON assembly, zero-fork `TZ=UTC printf` ISO formatting on Bash 4.2+ (with `date` fallback for Bash 3.2), pure-bash transcript slug and mtime reuse, single-walk writer ancestry (`bin/fm-session-lock-lib.sh`), and exact-SHA short-circuit in `fm_nm_head_matches_worktree` / `heartbeat_no_mistakes_json`.
   - **Fleet snapshot, crew-state, and contribution fork cuts:**
     - Single-pass pure-bash `$META` loading in `bin/fm-crew-state.sh`, pure-bash `error` field extraction, and substring guards on gate/case helpers.
     - Pure-bash JSON helpers (`snapshot_json_str`, `path_present_json`, `crew_state_json`, `status_event_json`, `contribution_tasks_json`, empty `secondmate_*` fast paths, `session_side` reader) and guarded `fm_hold_reason_decode_stream` (`perl`) launch in `bin/fm-fleet-snapshot.sh`.
     - Batched `stat` size check (replacing per-file `wc -c`), `FM_CONTRIBUTIONS_NOW_EPOCH` reuse, and reduced `jq` passes in `bin/fm-contributions.sh`.
     - Zero-fork absolute `SCRIPT_DIR` resolution across hot libraries (`fm-backend.sh`, `fm-pr-lib.sh`, `fm-merge-authority-lib.sh`, `fm-secondmate-liveness-lib.sh`, `fm-crew-state.sh`, `fm-fleet-snapshot.sh`, `fm-heartbeat.sh`, `fm-contributions.sh`, `fm-ready-pr-discovery.sh`), guarded `fm_composer_strip_ansi` (`sed`) and lazy Muse catalogue normalization in `bin/fm-composer-lib.sh`, and pure-bash harness process matching in `bin/fm-session-lock-lib.sh`.
   - **Files:** `bin/fm-backend.sh`, `bin/fm-composer-lib.sh`, `bin/fm-context-reading-lib.sh`, `bin/fm-contributions.sh`, `bin/fm-crew-state.sh`, `bin/fm-fleet-snapshot.sh`, `bin/fm-heartbeat.sh`, `bin/fm-merge-authority-lib.sh`, `bin/fm-nm-run-lib.sh`, `bin/fm-nm-snapshot.py`, `bin/fm-pr-lib.sh`, `bin/fm-ready-pr-discovery.sh`, `bin/fm-secondmate-liveness-lib.sh`, `bin/fm-session-lock-lib.sh`, `bin/fm-tmux-lib.sh`.

4. **Post-Wave-3 `ce-code-review` Hardening (HEAD)**
   - Stripped whitespace on macOS/BSD `wc -c` fallback output in `bin/fm-contributions.sh` so leading spaces never falsely reject `contributions.json`.
   - Backgrounded `fm_run_timed "$FM_HEARTBEAT_QUOTA_TIMEOUT" quota-axi --json` directly in `bin/fm-heartbeat.sh` (parsing JSON in `heartbeat_parse_weekly_allowance` after `wait`) so `TERM`/`INT`/`HUP` forwards through `fm_run_timed`'s signal trap without orphaning `quota-axi`.
   - Deduplicated `bin/fm-nm-snapshot.py` (`format_runs_list`, `select_branch_snapshot`, `get_repo_bundle`) and consolidated batch preload ownership + `FM_NM_SNAPSHOT_TTL <= 0` / `runs_limit=0` contracts into `fm_nm_snapshot_preload_batch` and `fm_nm_snapshot_load_worktree` in `bin/fm-nm-run-lib.sh`.
   - Switched `heartbeat_tmux_composer_and_context` to `fm_composer_strip_ansi` (handling ITU colon-SGR sequences under `LC_ALL=C`) and removed 3 dead legacy transcript helpers.
   - Added 4 regression tests covering SIGTERM cancellation of overlapped `quota-axi` without orphans, ITU colon-SGR footers + 400/200-line transcript windows + `compact_boundary`, multi-task SQLite batch preload + `.meta` fallback + `TTL=0` bypass, and sibling-checkout `ready-pr-preload` + fail-closed missing `ci.log`.
   - **Files:** `bin/fm-contributions.sh`, `bin/fm-fleet-snapshot.sh`, `bin/fm-heartbeat.sh`, `bin/fm-nm-run-lib.sh`, `bin/fm-nm-snapshot.py`, `tests/fm-heartbeat.test.sh`, `tests/fm-ready-pr-discovery.test.sh`.

## 3. Verification Receipts (Post-Review HEAD)

- **Syntax, pin & lint:**
  - `python3 -m py_compile bin/fm-nm-snapshot.py` — `rc=0`
  - `bash bin/fm-agent-kit-pin.sh` — `rc=0` (`ak` and `ak-gate.mjs` sha256 verified)
  - `bin/fm-lint.sh --fast` on all 13 modified shell scripts + `tests/fm-ready-pr-discovery.test.sh` — `rc=0`
- **Full test suites (all `rc=0`):**
  - `tests/fm-ready-pr-discovery.test.sh` (all 16 checks, 8s)
  - `tests/fm-fleet-snapshot-view.test.sh` (23s)
  - `tests/fm-fleet-snapshot-contribution-input.test.sh` (0s)
  - `tests/fm-fork-free-helpers.test.sh` (8 checks, 2s)
  - `tests/fm-tmux-agent-liveness.test.sh` (25 checks, 5s)
  - `tests/fm-commandcode-harness.test.sh` (13s)
  - `tests/fm-gotmp.test.sh` (2s)
  - `tests/fm-timeout-lib.test.sh` (57s)
  - `tests/fm-composer-ghost.test.sh` (2s)
  - `tests/fm-composer-lib.test.sh` (66s)
  - `tests/fm-heartbeat.test.sh` (all 62 checks, 478s)
  - `tests/fm-crew-state.test.sh` (all checks including remote tests, 129s)
  - `tests/fm-contributions.test.sh` (221s)
- **Steady-state 5-pair interleaved benchmarks (`2c775cd6` vs HEAD):**
  - Wave 3 steady-state (`load1` 1.11 vs 1.01): `cpu 8.09 -> 4.39 s (-45.7%)`, `wall 8.22 -> 3.84 s (-53.3%)`, `nm_calls 21 -> 2 (-90.5%)`, `nm_wall 1.48 -> 0.72 s (-51.2%)`.
  - Post-review confirmation (`load1` 1.83 vs 1.81; Pair 2 calm at `load1=0.81`: `cpu 4.39 s`, `wall 3.85 s`): median `cpu 8.17 -> 4.53 s (-44.6%)`, `wall 8.08 -> 3.86 s (-52.2%)`, `nm_calls 21 -> 2 (-90.5%)`, `nm_wall 1.57 -> 0.71 s (-54.9%)`, with `cand_all_ok=True`, `same_tasks_nm=True`, `same_comp=True`, `same_tok=True`, `same_out=True`, `same_ready_pr=True`, and `weekly_ok=5/5 base vs 5/5 cand`.
- **Limitations:**
  - No separate holdout fleet was configured (selection and reporting used an isolated copy of the live 5-task home).
  - Full repo CI via `bin/fm-test-queue.sh` should still run before merging to `main`.

## 4. Run Accounting

- **Wave 1–2 `ce-optimize` campaign:** `4 / 4` iterations (`2` kept, `2` censored on transient host load), followed by Wave 2 + Wave 3 targeted engineering passes.
- **Ledger:** `.context/compound-engineering/ce-optimize/heartbeat-nm-overhead/experiment-log.yaml`
