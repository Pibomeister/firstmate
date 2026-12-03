# Watcher identity validation

TL;DR: This test phase checks startup identity publication and safe recovery of an abandoned watcher lock at target `7a6d84c6bbe6a7f2802c170ad9b4e2b8b86497f3`. All isolated live scenarios and scoped regression checks passed. No source or test changes were needed. The test-phase verdict is **go**. No decision is requested here.

## Scope and oracle

The author requires bounded identity retries, no published empty identity, clean nonzero failure and lock release, and replacement only when the recorded holder is positively verified. Review decisions additionally require generation and home checks, preservation across concurrent publication, bounded failed stops, and root verification before admitting a descendant snapshot. Expected results come from those requirements, rather than implementation string checks.

This run executed the unmodified product scripts on macOS in marked disposable homes under the gate worktree. A private tmux server used `.validation/lab.sock` and the non-default `fm-lab-empty-pid` session. No harness login, real fleet home, fleet pane, or credential store was used. No UI layout changed; CLI transcripts and persisted lock state are the relevant product evidence.

## Product evidence

- `live-transcript.log`: real watcher and arm commands, injected transient/permanent empty OS reads, typed failure, lock release and relaunch, recovery by arm/restart/detach-hold/stop, default `$FM_HOME/state`, unsafe generation refusals, unrelated root and descendant survival, and concurrent startup preservation.
- `tree-transcript.log`: the production stop-tree function ran on real processes. A process-table wrapper synchronized an actual root exec during snapshotting. The real changed identity caused the snapshot to be discarded; root and child survived. Stable root and descendant identities allowed both processes to be stopped.
- `scenarios.json`: the live scenario results. These establish local macOS behavior with synthetic fault inputs; they do not claim Linux-kernel or production-fleet validation.
- `live.py` and `tree.py`: the exact disposable drivers, retained for inspection.

## Regression checks and negative control

`focused.py` executes each named selector separately through the real test files. Individual selector commands are allowed directly by the repository runbook. `focused-results.json` records each command and its actual exit code. The corresponding per-selector log is retained.

The same transient regression selector was also executed against an isolated source fixture containing the base watcher from `cf6aff5cbf0f6a14db2215ae4e799aa09c581944`, with target dependencies and tests. It failed with `watcher left an empty pid-identity after a transient identity failure` (exit 1), reproducing the failure. The target selector passed. See `base-transient-regression.log`.

Full-file watcher-lock and watch-arm suite commands were initially submitted through the machine-wide test queue. Both were canceled with exit 143 while still waiting, before their test workloads began. Scoped single-test selectors replaced them; no complete repository suite was run. Their queue logs remain as `watcher-lock-suite.log` and `watch-arm-suite.log`.

## Setup correction

The initial custom driver blocked in a subprocess while its watcher child exited. Without a concurrent waiter, that child remained a zombie, so `kill -0` still reported it present and the stop command refused success. The driver was corrected to reap children concurrently, matching an ordinary shell parent. The corrected full live run passed. The original setup transcript and result are retained as `setup-attempt-*`; they are not target product failures. Explicitly stopping a running arm's watcher during cleanup can print its expected no-actionable-wake/143 close result after successful recovery; the stop command itself is separately checked.

## Completion

All listed selectors exited 0. Both live drivers exited 0. The negative-control regression exited 1 as expected. The initial setup-only failure was corrected and re-driven. The Linux `/proc` environment subcase is capability-skipped on this macOS host; simulated effective-default regressions still ran, and no Linux-kernel live result is claimed. Signal-denial and precise marker-publication races are supplemental injected regression tests, not additional live-OS scenarios.

Every started tool session has returned. The scoped process-table audit found no remaining command process from this checkout. The private tmux server is stopped. Disposable fixtures were removed, the worktree is clean, and HEAD remains at the target commit. See `cleanup.log`. No lint, static analysis, complete repository test suite, push, PR, or CI phase was run.
