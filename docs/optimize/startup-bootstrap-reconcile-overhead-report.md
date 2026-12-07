# Optimization Report: `startup-bootstrap-reconcile-overhead`

- **Branch:** `optimize/startup-bootstrap-reconcile-overhead` (off `origin/main` `ffc1f3793e7e6dca9019b04518b09c7fa6ec7b24`)
- **Original Baseline Commit (Phase 1 harness):** `815a60ad7aca9df56f520d644415e4c305dad5c7`
- **Final Kept Optimization Commit:** `cf55421f8f1927fdf2553841dc40fcb01dc04f77`
- **Post-Review Hardening Commit:** `c7febd17215df23df31481002d045567004cd47b`
- **Status:** Target reached (`stopping.target_reached: true`) in 3 kept iterations; `ce-code-review`, full ShellCheck `0.11.0`, and deferred pre-merge verification complete.

---

## 1. Executive Summary & Interleaved Confirmation

This optimization reduces CPU and wall-clock overhead across Firstmate's non-colliding startup, local bootstrap, and inactive-outcome reconciliation path (`bin/fm-bootstrap.sh`, `bin/fm-session-start.sh`, `bin/fm-inactive-reconcile.sh`, and their mutable helpers) without modifying any files owned by PRs #416, #418, #421, `bin/fm-watch.sh`, or `fmd/`.

### Primary Workload (12-Task Home, 5 Alternating Interleaved Pairs via `measure.sh`, Scored by `decide.mjs`)

| Metric | Target | Baseline (`815a60ad`) | Final (`cf55421f`) | Delta | Relative Change | Post-Review Sanity (`c7febd17`, 1-sample) |
|---|---:|---:|---:|---:|---:|---:|
| **`startup_reconcile_total_cpu_s`** (primary) | `<= 3.648 s` | **9.2564 s** (CV 2.98%) | **3.1633 s** (CV 4.44%) | **-6.0931 s** | **-65.8%** | **2.9215 s** |
| **`startup_reconcile_total_wall_s`** (required) | `<= 3.696 s` | **8.2620 s** (CV 2.75%) | **2.9105 s** (CV 4.07%) | **-5.3515 s** | **-64.8%** | **2.6690 s** |
| `bootstrap_local_cpu_s` (Stage 1) | — | 3.863 s | 1.091 s | -2.772 s | -71.8% | 1.103 s |
| `session_start_digest_cpu_s` (Stage 2) | — | 4.040 s | 1.963 s | -2.077 s | -51.4% | 1.716 s |
| `inactive_reconcile_total_cpu_s` (Stage 3) | — | 1.447 s | 0.106 s | -1.341 s | -92.7% | 0.103 s |

- Interleaved primary CPU samples (`815a60ad`): `[9.4894, 9.3539, 8.7628, 9.2564, 9.2290]`
- Interleaved primary CPU samples (`cf55421f`): `[3.2831, 3.1633, 3.0411, 3.2637, 2.9618]`
- Interleaved primary wall samples (`815a60ad`): `[8.4618, 8.3258, 7.8540, 8.2620, 8.2355]`
- Interleaved primary wall samples (`cf55421f`): `[3.0018, 2.9105, 2.8047, 2.9917, 2.7330]`

### Holdout Workload (20-Task Home, Interleaved Pair via `measure.sh`, Scored by `decide.mjs`)

| Metric | Baseline (`815a60ad`) | Final (`cf55421f`) | Delta | Relative Change | Post-Review Sanity (`c7febd17`) |
|---|---:|---:|---:|---:|---:|
| **`startup_reconcile_total_cpu_s`** | **11.6583 s** | **3.5329 s** | **-8.1254 s** | **-69.7%** | **3.2270 s** |
| **`startup_reconcile_total_wall_s`** | **10.4630 s** | **3.2514 s** | **-7.2116 s** | **-68.9%** | **2.9483 s** |
| `bootstrap_local_cpu_s` (Stage 1) | 5.143 s | 1.297 s | -3.846 s | -74.8% | 1.340 s |
| `session_start_digest_cpu_s` (Stage 2) | 4.594 s | 2.119 s | -2.475 s | -53.9% | 1.765 s |
| `inactive_reconcile_total_cpu_s` (Stage 3) | 1.921 s | 0.116 s | -1.805 s | -94.0% | 0.122 s |

`decide.mjs` verdict on interleaved confirmation: `decision: "keep"`, `eligible: true`, `holdout.agrees: true`, `target_reached: true`, `regressions: []`, `violated_objectives: []`.

### Degenerate Gates (6/6 Passing Across All Primary, Holdout, and Post-Review Runs)

| Gate | Primary (14/14 cases) | Holdout (16/16 cases) |
|---|---|---|
| `bootstrap_parity_passed` | `1` (`parity_bootstrap: true`) | `1` (`parity_bootstrap: true`) |
| `session_start_parity_passed` | `1` (`parity_session_start: true`) | `1` (`parity_session_start: true`) |
| `inactive_reconcile_parity_passed` | `1` (`parity_inactive_reconcile: true`) | `1` (`parity_inactive_reconcile: true`) |
| `portability_guard_passed` | `1` (Bash 3.2, paired `stat -f`/`stat -c`, Ubuntu 26.04 uutils, `bash -n`) | `1` |
| `contract_tests_passed` | `1` (`9/9` suites) | `1` (`11/11` suites) |
| `shellcheck_passed` | `1` (ShellCheck `0.11.0`) | `1` (ShellCheck `0.11.0`) |

---

## 2. Iteration Log & Budgets

- **Stopping Trigger:** `stopping.target_reached: true` on Iteration 3 (`3 / 4` iterations used, `1952 s` / `3600 s` active time budget, `0` plateaus, `0` external dependencies installed, `$0` judge cost).

| Iter | Commit | Summary of Changes | Primary CPU Median | Primary Wall Median | Holdout CPU | Verdict |
|---:|---|---|---:|---:|---:|---|
| Base | `815a60ad` | Immutable Phase 1 measurement harness (`tools/eval/*`) | 9.1209 s | 8.2141 s | 11.7180 s | Baseline |
| 1 | `e481ff7c` | **Stage 1:** Single-`perl` canonicalization & batch meta validation, pure-Bash control-byte/row/version parsing, sweep source reuse, cached `lavish-axi` version | 7.0767 s (`-22.4%`) | 6.4354 s | 8.7885 s (`-25.0%`) | **keep** |
| 2 | `da2ffc1c` | **Stage 2:** Single-`python3` shared-state snapshot, single-`perl` task observation prep, in-process harness & supervision-instructions rendering, Linux `/proc` ancestry zero-fork fast path (ps fallback preserved), pure-Bash backlog/context formatting | 4.8252 s (`-47.1%`) | 4.4107 s | 6.1372 s (`-47.6%`) | **keep** |
| 3 | `cf55421f` | **Stage 3 + Stage 1:** Early non-secondmate poll cooldown exit before library sourcing, deferred heavy library loading, single-`perl` mtime/kind pre-index, cached clock, pre-lock age filter (full locked TOCTOU re-check preserved on due tasks), bounded `tasks-axi list --state in_flight` sweep pre-filter, lazy `fm-ledger.sh` libs | 2.9602 s (`-67.5%`) | 2.7346 s | 3.1442 s (`-73.2%`) | **keep (`target_reached`)** |
| Review | `c7febd17` | **`ce-code-review` + full ShellCheck hardening:** `\x1f` field delimiters in `print_startup_task_observations`, exact `status_line_verb` `done` PR extraction, `fm_backend_of_meta`/`fm_backend_target_of_meta` alignment, strict `spawn_gen` numeric parsing, newline-in-path guard in shared-state batch, numeric PID validation in `/proc` readers, arg-count guard on early poll fast path, dead-code & `SC2034`/`SC2329` cleanup | 2.9215 s (sanity) | 2.6690 s (sanity) | 3.2270 s (sanity) | Verified |

---

## 3. Scope Compliance & Zero-Overlap Proof

Modified production scripts (10 of 13 `scope.mutable` files):
1. `bin/fm-backlog-transition-lib.sh`
2. `bin/fm-bootstrap.sh`
3. `bin/fm-cursor-lib.sh`
4. `bin/fm-harness.sh`
5. `bin/fm-inactive-reconcile.sh`
6. `bin/fm-ledger.sh`
7. `bin/fm-quota-axi-lib.sh`
8. `bin/fm-session-start.sh`
9. `bin/fm-supervision-instructions.sh`
10. `bin/fm-tasks-axi-lib.sh`

Supporting evaluation and documentation files:
- `tools/eval/measure_startup_bootstrap_reconcile.py` and `tools/eval/run-startup-bootstrap-reconcile-measure.sh` (reproducible measurement harness, following PR #421 convention)
- `docs/optimize/startup-bootstrap-reconcile-overhead-report.md` and `docs/documentation-audiences.json`

**Zero overlap** with `scope.immutable`, sibling PRs #416 (`fm-heartbeat.sh`, `fm-fleet-snapshot.sh`, `fm-crew-state.sh`), #418 (`fm-wake-drain.sh`, `fm-classify-lib.sh`), #421 (`fm-guard.sh`, `fm-captain-hold.sh`), `bin/fm-watch.sh`, `fmd/`, or `tests/`.

---

## 4. `ce-code-review` & Deferred Pre-Merge Verification

### Code Review Findings Resolved in `c7febd17`
1. **High — Empty-field collapse in `bin/fm-session-start.sh`:** Switched `print_startup_task_observations` and its batch endpoint probe from `IFS=$'\t'` (whitespace IFS collapses consecutive tabs when `window=` is absent) to non-whitespace ASCII Unit Separator (`\x1f`).
2. **High — Backend default & target parity in `bin/fm-session-start.sh`:** Aligned Perl observation pre-pass with `fm_backend_of_meta` (default `tmux`) and `fm_backend_target_of_meta` (`terminal` for `orca`, `t3_thread_id` for `t3code`, else `window`).
3. **High — Status-line `done` PR extraction in `bin/fm-session-start.sh`:** Replicated `status_line_verb` stripping (`:`, `[...]`, `corr=...`) so stamped `done [at=...]: PR ...` and correlated lines match identically.
4. **Medium — Numeric & boundary hardening:** Strict `spawn_gen` regex (`/\As?([0-9]+)(?:\.|\z)/`), newline-in-path guard on the single-`python3` shared-state batch, numeric PID validation before `/proc/$pid/{stat,cmdline}` reads in `bin/fm-harness.sh`, fallback `fm_cursor_argv0_for_pid` when `comm` is empty, and `[ "$#" -le 2 ]` guard on the early poll cooldown fast path in `bin/fm-inactive-reconcile.sh`.
5. **Lint — Full `--external-sources` ShellCheck `0.11.0`:** Removed dead `compact_backlog_rows`/`backlog_row_ids` and unused locals (`has_record`, top-level `CONFIG`, `rec_kind` -> `_`), and annotated indirect `fm_run_timed_fn` callees with `SC2329`.

### Pre-Merge Lint & Test Suite Results (WSL2 Ubuntu 26.04.1 LTS + Native Linux `/var/tmp` Clone)

| Check / Suite | Branch (`c7febd17`) | Untouched `origin/main` (`ffc1f379`) | Assessment |
|---|---|---|---|
| Full non-`--fast` `bin/fm-lint.sh` (all 10 modified scripts + `tools/eval/run-startup-bootstrap-reconcile-measure.sh`; ShellCheck `0.11.0`, `--external-sources`, backend-purity, tmux-socket) | **PASS (`rc=0`)** | — | Clean |
| `bin/fm-lint-workflows.sh` (`actionlint 1.7.12`) | **PASS (`rc=0`, 3 workflows)** | — | Clean |
| `bin/fm-doc-audience-check.sh` | **PASS (`rc=0`)** | — | Clean |
| Eval contract suites (9 primary + 2 holdout = 11 suites) | **PASS (`11/11`)** | — | Clean |
| `tests/fm-ledger.test.sh` (`TMPDIR=/var/tmp`) | **PASS (`rc=0`, 28/28)** | — | Clean (WSL `/tmp` 3.7 GiB triggers host 5 GiB disk-alarm) |
| `tests/fm-backlog-atomicity.test.sh` (Linux clone in `/var/tmp`) | **PASS (`rc=0`)** | — | Clean (Windows `.git` worktree pointer unreadable to WSL Linux `git`) |
| `tests/fm-cursor-primary.test.sh` | **PASS (`rc=0`)** | — | Clean |
| `tests/fm-cursor-primary-live-e2e.test.sh` | **PASS (`rc=0`, opt-in skip)** | — | Clean |
| `tests/fm-bootstrap.test.sh` | `rc=1` (line 213: `.fleet-observation-contribution-input`) | **Identical `rc=1` (line 213)** | Pre-existing on `origin/main` (from immutable `bin/fm-fleet-snapshot.sh`) — zero regression |
| `tests/fm-session-start.test.sh` | `rc=1` (line 76: runtime-bound `make_hanging_tool git` finishes inside 3s; 75/76 pass) | **Identical `rc=1` (line 75)** | Pre-existing on `origin/main` (`FM_BOOTSTRAP_NETWORK` defers `fleet_sync`) — zero regression |
| `tests/fm-quota-choose.test.sh` | `rc=1` (line 74: worktree `.agents/skills/ask-user-authority/SKILL.md`; 71/72 pass) | **Identical `rc=1` (line 74)** | Pre-existing on `origin/main` — zero regression |

### Platform Note
- Bash 3.2 and BSD `stat -f %m` compatibility were statically enforced via `portability_guard_mutable` and paired `OSTYPE`/`uname` branches across all 10 modified scripts, and non-Linux `ps` fallback semantics were audited in `bin/fm-harness.sh`. A live macOS Bash 3.2 CI or host verification pass is recommended before merging to `main`.
