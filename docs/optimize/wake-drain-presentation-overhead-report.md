# Optimization Report: `wake-drain-presentation-overhead`

- **Branch:** `optimize/wake-drain-presentation-overhead`
- **Original baseline commit:** `bd437ff1c9cb331065b738e0bfd6e1c12977f995` (branched from `origin/main` `721c8cd8`, synced with `origin/main` `5a271ffe`)
- **Final optimization commit:** `874bb67b2e24c9ca6cba148145177d0afa3b9a4b` (3 kept iterations atop `bd437ff1`)
- **Post-review fix commit:** `f1fd5e916e271063d893880bc74ba0189105bb3f` (code-review & full pre-merge suite fixes)
- **Stopping criteria met:** `target_reached: true` (all 4 required objectives met on primary and agreed on holdout), `max_iterations: 4` (4/4 serial iterations: 3 kept, 1 degenerate reverted), `max_hours: 1` active.
- **Dependencies added:** none (`dependencies.approved: []`).

---

## 1. Before vs. After Results (Original Baseline `bd437ff1` -> Confirmed Final `874bb67b`)

Final optimization gains were confirmed directly against the original baseline commit (`bd437ff1`) via one interleaved pairing on primary (5 alternating baseline/final pairs, 10 runs total) and one paired run on holdout, both through `ce-optimize/scripts/measure.sh` and scored by `ce-optimize/scripts/decide.mjs`.

### 1.1 Primary Workload (12-Task Home — 5 Interleaved Pairs, Median)

| Required Objective | Target | Baseline (`bd437ff1`) | Confirmed (`874bb67b`) | Absolute Delta | Relative Change | Target Status |
|---|---:|---:|---:|---:|---:|---|
| `wake_drain_total_cpu_s` (primary) | `<= 2.000 s` | `7.103 s` (CV 2.60%) | **`1.268 s`** (CV 4.33%) | `-5.835 s` | **`-82.1%`** | **MET** (`0.732 s` margin) |
| `wake_drain_total_wall_s` | `<= 1.800 s` | `6.383 s` (CV 1.78%) | **`1.155 s`** (CV 4.16%) | `-5.228 s` | **`-81.9%`** | **MET** (`0.645 s` margin) |
| `wake_drain_empty_cpu_s` | `<= 0.700 s` | `2.916 s` (CV 5.05%) | **`0.398 s`** (CV 2.89%) | `-2.518 s` | **`-86.3%`** | **MET** (`0.302 s` margin) |
| `wake_drain_empty_wall_s` | `<= 0.600 s` | `2.654 s` (CV 4.31%) | **`0.369 s`** (CV 2.47%) | `-2.285 s` | **`-86.1%`** | **MET** (`0.231 s` margin) |

*Post-code-review sanity check (`f1fd5e91`, pure-Bash lock paths restored): `wake_drain_total_cpu_s = 1.250 s`, `wake_drain_total_wall_s = 1.151 s`, `wake_drain_empty_cpu_s = 0.385 s`, `wake_drain_empty_wall_s = 0.359 s` (all 7 parity + ShellCheck checks passed).*

### 1.2 Held-Out Workload (20-Task Mixed Fleet — Paired Original Baseline vs. Final)

| Required Objective | Baseline (`bd437ff1`) | Confirmed (`874bb67b`) | Absolute Delta | Relative Change | Holdout Agreement |
|---|---:|---:|---:|---:|---|
| `wake_drain_total_cpu_s` | `12.547 s` | **`1.134 s`** | `-11.414 s` | **`-91.0%`** | Agreed (`improved`) |
| `wake_drain_total_wall_s` | `11.234 s` | **`1.037 s`** | `-10.197 s` | **`-90.8%`** | Agreed (`improved`) |
| `wake_drain_empty_cpu_s` | `4.579 s` | **`0.352 s`** | `-4.228 s` | **`-92.3%`** | Agreed (`improved`) |
| `wake_drain_empty_wall_s` | `4.207 s` | **`0.329 s`** | `-3.877 s` | **`-92.2%`** | Agreed (`improved`) |

*Post-code-review holdout sanity check (`f1fd5e91`): `wake_drain_total_cpu_s = 1.281 s` (`-89.8%`), `wake_drain_total_wall_s = 1.167 s` (`-89.6%`), `wake_drain_empty_cpu_s = 0.403 s` (`-91.2%`), `wake_drain_empty_wall_s = 0.376 s` (`-91.1%`).*

### 1.3 Diagnostic Phase Breakdown (Confirmed Interleaved Pairing `bd437ff1` -> `874bb67b`)

| Diagnostic Metric | Primary (12-Task) | Holdout (20-Task) |
|---|---:|---:|
| `wake_drain_active_cpu_s` | `3.850 s -> 0.620 s` (`-83.9%`) | `7.613 s -> 0.568 s` (`-92.5%`) |
| `wake_drain_active_wall_s` | `3.450 s -> 0.576 s` (`-83.3%`) | `6.749 s -> 0.525 s` (`-92.2%`) |
| `wake_drain_ack_cpu_s` | `0.329 s -> 0.252 s` (`-23.3%`) | `0.356 s -> 0.215 s` (`-39.6%`) |
| `wake_drain_cold_cpu_s` | `2.677 s -> 0.794 s` (`-70.3%`) | `4.126 s -> 1.229 s` (`-70.2%`) |
| `phase_snapshot_ms` | `183.0 ms -> 10.5 ms` (`-94.3%`) | `262.1 ms -> 9.9 ms` (`-96.2%`) |
| `phase_unread_ms` | `428.6 ms -> 16.8 ms` (`-96.1%`) | `895.3 ms -> 20.4 ms` (`-97.7%`) |
| `phase_open_decisions_ms` | `193.5 ms -> 14.2 ms` (`-92.7%`) | `325.1 ms -> 16.4 ms` (`-95.0%`) |
| `phase_ack_commit_ms` | `439.7 ms -> 26.0 ms` (`-94.1%`) | `897.5 ms -> 29.4 ms` (`-96.7%`) |
| `phase_divergence_ms` | `305.6 ms -> 142.3 ms` (`-53.5%`) | `392.4 ms -> 144.4 ms` (`-63.2%`) |
| `phase_guard_ms` | `56.6 ms -> 45.0 ms` (`-20.5%`) | `56.6 ms -> 44.0 ms` (`-22.3%`) |
| `phase_backstop_ms` (cold microprobe) | `566.8 ms -> 564.5 ms` (`-0.4%`) | `1,031.8 ms -> 929.7 ms` (`-9.9%`) |

---

## 2. Iteration-by-Iteration Accounting

| Iter | Category | Hypothesis (Summary) | Verdict | Commit | Primary Delta (vs. prev best) | Holdout Delta (vs. prev best) | Takeaway |
|---:|---|---|---|---|---|---|---|
| **1** | `architecture` | Single-exec `stat` batch helper + batched `status_presentation_snapshot`, `status_snapshot_latest_events_batch`, `scan_unread_surface_snapshot`, warm-hit `scan_open_decisions_snapshot`, and batched `acknowledge`/`commit` | **KEPT** | `a6630741` | `total_cpu`: `7.137 -> 3.171 s` (`-55.6%`)<br>`empty_wall`: `2.683 -> 0.862 s` (`-67.9%`) | `total_cpu`: `12.340 -> 4.950 s` (`-59.9%`)<br>`empty_wall`: `4.203 -> 0.942 s` (`-77.6%`) | Eliminated $O(N^2)$ cursor-manifest re-reads and per-task `stat`/temp-file forks. |
| **2** | `data-handling` | Batched `fm_wake_print_annotations` & `fm_wake_unread_events` + empty-queue `retire` skip + Perl `consume_actor_rows_locked` | **DEGENERATE** (reverted) | *(reverted)* | Sample 1: `3.171 -> 2.367 s`, failed `fm-wake-ledger.test.sh` | *(skipped)* | Perl `consume_actor_rows_locked` bypassed `fm-wake-ledger.test.sh`'s `PATH`-injected failing `sort` stub. Keep `LC_ALL=C sort -n -u`. |
| **3** | `preprocessing` | Batched annotations & empty-queue retire skip (preserving `sort` seam) + fast `status_scan_parent_channel_exclude` + single-pass Perl `fm-captain-hold.sh diverged` + in-process `fm-guard.sh` + zero-fork `.git/HEAD` tangle check + cached `uname -s` | **KEPT** | `faf71abd` | `total_cpu`: `3.171 -> 1.949 s` (`-38.5%`)<br>`empty_wall`: `0.862 -> 0.692 s` (`-19.7%`) | `total_cpu`: `4.950 -> 1.911 s` (`-61.4%`)<br>`empty_wall`: `0.942 -> 0.682 s` (`-27.6%`) | Hit both CPU targets; exposed `+135 ms` `phase_guard_ms` regression from `command -v <fn>` PATH scans. |
| **4** | `algorithm` | Short-circuit `print_branch_outcomes_section` when `branch-outcomes.jsonl` is empty/absent before `fm_supervision_host_outcomes_drained`, replace shell-function `command -v` checks with `declare -F`, fast-return absent recovery markers, defer `fm-classify-lib.sh` source in `diverged` | **KEPT** | `874bb67b` | `total_cpu`: `1.949 -> 1.266 s` (`-35.0%`)<br>`empty_wall`: `0.692 -> 0.363 s` (`-47.6%`) | `total_cpu`: `1.911 -> 1.137 s` (`-40.5%`)<br>`empty_wall`: `0.682 -> 0.334 s` (`-51.0%`) | Cleared all 4 required targets with large margin; dropped `phase_guard_ms` to `45 ms` and cut `~219 ms`/drain empty branch-outcomes probe. |

**Run accounting:** 4 serial experiments (`Kept: 3`, `Degenerate: 1`, `Rejected: 0`, `Not selected: 0`, `Inconclusive: 0`, `Deferred: 0`, `Errors/Timeouts: 0`). Judge cost: `$0`. Per-case regressions: `[]`.

---

## 3. Summary of Kept Optimizations (7 Mutable Scripts + Hermetic Harness)

- **`bin/fm-classify-lib.sh`**: single-exec `_fm_status_stat_batch_lines` (portable Linux/Darwin `stat`); batched `status_presentation_snapshot`, `status_snapshot_latest_events_batch`, `scan_unread_surface_snapshot`, `status_acknowledge_presented_snapshot`, and `status_commit_presentation_snapshot` (preserving `FM_STATUS_*_READER` and `FM_OPEN_DECISIONS_READ_PROBE` test seams and duplicate-key rejection); warm-hit `scan_open_decisions_snapshot`; fast-return `status_scan_parent_channel_exclude` when `.fm-secondmate-home` is absent; `declare -F` for shell-function checks.
- **`bin/fm-wake-lib.sh`**: batched `fm_wake_print_annotations` (passing `"${c_files[@]}"` on `@ARGV` for `O_NOFOLLOW` race hooks, skipping unreadable/symlinked files without suppressing siblings, falling back cleanly on batch-stat race); single-`perl` `fm_wake_unread_events`; pure-Bash `_fm_proc_starttime_to` and `IFS= read -r` PID reads in lock helpers; fast-return `fm_recovery_marker_snapshot` when marker and lock are absent; `declare -F` for all 8 shell-function guards.
- **`bin/fm-wake-drain.sh`**: batched snapshot/backstop/unread/ack/commit integration; empty-queue skip in `retire_unconsumable_rows_locked`; consolidated `ENVIRON`-safe `awk` passes in `inactive_outcome_fingerprints` and `ACK_REMOVED` (preserving `LC_ALL=C sort -n -u` in `consume_actor_rows_locked`); pre-check `$STATE` + `tasks-axi` before divergence subprocess; short-circuit `print_branch_outcomes_section` on `[ -s "$STATE/branch-outcomes.jsonl" ] || return 0` before `fm_supervision_host_outcomes_drained`; in-process `fm_guard_main` via `FM_GUARD_LIB_ONLY=1`; zero-fork `BASHPID` with Bash 3.2 fallback for `worker.pid`.
- **`bin/fm-captain-hold.sh`**: lazy library sourcing for `diverged` subcommand (deferring `fm-classify-lib.sh` until candidate matches exist); single-pass `perl` resolved-key scan with original Bash fallback; `declare -F` for shell-function check.
- **`bin/fm-tangle-lib.sh`**: zero-fork `.git/HEAD` + `.git/refs/remotes/origin/HEAD` fast path in `fm_primary_tangle_branch` for standard primary checkouts (falling back to `git` for worktrees, packed-refs edge cases, or `.fm-primary-home`).
- **`bin/fm-guard.sh`**: `declare -F` library load guards (eliminating `~205 ms` of `$PATH` scans across Windows mounts in WSL2) and `FM_GUARD_LIB_ONLY=1` `fm_guard_main` entrypoint.
- **`bin/fm-supervision-lib.sh`**: cached `_FM_SUP_UNAME_S` for `fm_sup_stat_mtime` and `fm_epoch_seconds_to` via `declare -F` instead of `date +%s`.
- **`tools/eval/measure_wake_drain.py`** & **`tools/eval/run-wake-drain-measure.sh`**: hermetic ephemeral-`/tmp` measurement harness covering 12-task primary, 20-task holdout, parity assertions, contract tests, and ShellCheck `0.11.0`.

---

## 4. `ce-code-review` Findings & Pre-Merge Verification

### 4.1 `ce-code-review` Findings Fixed in `f1fd5e91`
1. **High — `bin/fm-wake-drain.sh` corrupted local variable & comments:** Restored `local dir owner worker` (previously truncated to `worke` by a shell-quoting glitch) and 14 truncated comment lines.
2. **High — `bin/fm-wake-lib.sh` `fm_wake_print_annotations` unreadable-file skip & `O_NOFOLLOW` `@ARGV` hook:** Changed unreadable/symlinked file handling from `return 1` to `continue` (with batch-stat fallback to the per-file loop) and passed `"${c_files[@]}"` on `perl`'s `@ARGV` so `tests/fm-wake-queue.test.sh`'s symlink-swap race hook triggers identically.
3. **High — `bin/fm-wake-lib.sh` `fm_lock_try_create` barrier ordering (`tests/fm-captain-hold-lifecycle.test.sh` #56):** Removed Perl wrappers from `fm_lock_try_create` and `fm_lock_release` (retaining pure-Bash `IFS= read -r` PID reads and the early existence check) so `fm-teardown.sh` acquires its task lock before its first `perl` call, fixing `test_merge_entrypoints_refuse_a_reused_task_incarnation` (69/69 pass) with zero measurable performance regression.
4. **Medium — `bin/fm-classify-lib.sh` duplicate manifest key rejection:** Enforced `exit 1 if exists $m_ident{$rt};` in `status_snapshot_latest_events_batch` and `status_commit_presentation_snapshot` to match `status_presentation_cursor_offset`.
5. **Medium — `bin/fm-wake-drain.sh` `awk -v` backslash safety & ShellCheck `SC2034`:** Switched `awk` path/prefix inputs to `ENVIRON[...]` and added `SC2034` annotations for `FM_GUARD_LIB_ONLY` and `FM_RECOVERY_MARKER_QUEUED`, bringing full (non-`--fast`, source-following) `bin/fm-lint.sh` to exit code `0`.

### 4.2 Full Pre-Merge Test & Lint Results (WSL2 Ubuntu 26.04.1 LTS)

- **Full `bin/fm-lint.sh` (non-`--fast`, source-following, ShellCheck `0.11.0` + backend-purity + tmux-socket across all 8 modified shell scripts):** **PASS (`rc=0`)**
- **`bin/fm-doc-audience-check.sh`:** **PASS (`rc=0`)**
- **Core contract suites (7/7 PASS):**
  - `tests/fm-classify-corr-token.test.sh`: `16/16 ok`
  - `tests/fm-classify-decision-key.test.sh`: `25/25 ok`
  - `tests/fm-guard-stale-banner.test.sh`: `37/37 ok`
  - `tests/fm-wake-drain-latency.test.sh`: `1/1 ok`
  - `tests/fm-wake-drain-open-decisions.test.sh`: `9/9 ok`
  - `tests/fm-wake-drain-open-decisions-cursor.test.sh`: `10/10 ok`
  - `tests/fm-wake-ledger.test.sh`: `20/20 ok`
- **Captain hold, supervision, and daemon suites (11/11 PASS):**
  - `tests/fm-captain-hold-lifecycle.test.sh`: `69/69 ok`
  - `tests/fm-wake-daemon-lifecycle-e2e.test.sh`: `2/2 ok`
  - `tests/fm-supervision-bounds.test.sh`: `6/6 ok`
  - `tests/fm-supervision-events.test.sh`: `10/10 ok`
  - `tests/fm-supervision-host.test.sh`: `24/24 ok`
  - `tests/fm-supervision-host-drain.test.sh`: `17/17 ok`
  - `tests/fm-supervision-host-fork.test.sh`: `10/10 ok`
  - `tests/fm-supervision-host-hook.test.sh`: `24/24 ok`
  - `tests/fm-supervision-host-mirror.test.sh`: `5/5 ok`
  - `tests/fm-supervision-host-park.test.sh`: `21/21 ok`
  - `tests/fm-supervision-instructions.test.sh`: `17/17 ok`
- **Host-specific WSL2/Ubuntu 26.04 caveats (verified non-regressions; full coverage runs on GitHub Actions Linux + macOS CI):**
  - `tests/fm-wake-drain-unread-status.test.sh` (`1/2 ok`) & `tests/fm-wake-drain-outcome-backstop.test.sh` (`7/8 ok`): both fail identically on untouched `origin/main` (`5a271ffe`) on the single `>&-` closed-stdout `command cat` sub-case under Ubuntu 26.04 `uutils` coreutils `0.10.0`.
  - `tests/fm-tangle-guard.test.sh` (`5/6 ok`): all 5 `fm_primary_tangle_branch` / guard / bootstrap / brief cases pass; #6 (`fm-spawn.sh`) fails in WSL because the worktree `.git` pointer uses a Windows `C:/...` path unreadable to Linux `git`.
  - `tests/fm-wake-queue.test.sh` (`80/81 ok`): all 80 lock, queue, enrichment, `O_NOFOLLOW` race, actor-grant, recovery, and local-liveness assertions pass; #81 (`fm-watch.sh` remote-SSH `sleep 4` window) timed tight under WSL2 9p NTFS mount latency (untouched `bin/fm-watch.sh`).
