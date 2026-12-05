# Watcher beacon validation at 0e9a9e00

Test-phase verdict: **go**. The changed watcher passed every isolated live scenario. The decision and guard suites passed. The lock suite passed after correcting a test-only startup confirmation budget. This report is evidence for the Test phase; it grants no merge or deployment authority.

Product revision: `0e9a9e00de174d0de6f8bacad0d2b44700f57a8e`. The final lock-suite run additionally includes the uncommitted test-only patch in `fixture-repair.patch` (SHA-256 `7fff83841f4993003ea034bf95880b7a10a5d56dd9429057a7c122a9949d1228`).
Base: `c32c711e7da74971cd5daeeb62c8cab702822f6c`.

## Method and independent oracle

The real `bin/fm-watch.sh`, `fm-guard.sh`, `fm-afk-contract.sh`, durable wake writer, and captain-hold CLI ran in marked disposable lab homes under this gate worktree. Inputs were synthetic task status records, prior page claims, and completed council records. The configured status-identity reader paused real filesystem reads and returned the real file device/inode. No watcher, status-fold, or guard function was replaced.

The acceptance contract supplies the oracle: completion of each record restores liveness, while a read or page that has not returned cannot refresh it. At each paused read, the driver aged only the disposable home's beacon by 400 seconds, retained its exact mtime during the block, and invoked the real guard with the unchanged default 300-second grace. After release, the next record or post-scan revalidation had to observe a fresh beacon. These are controlled timestamp faults, not a performance benchmark or a claim of actual 400-second I/O latency.

Each row below is one executed run. Target entries include the final scan-fold boundary before revalidation where applicable. The full per-read guard output and ownership replies are retained in `live-results.json`; the PR comparison is in `pr355-live-results.json`.

| Executed code / scan | Observed beacon ages at successive read boundaries (seconds) | Exit |
|---|---|---|
| target-age-main | 0.85, 0.62, 0.43, 0.6, 0.45 | 0 |
| target-retry | 0.47, 0.15, 0.1, 0.09 | 0 |
| target-council-results | 0.48, 0.16, 0.14, 0.13 | 0 |
| target-council-main | 0.19, 0.13, 0.2, 0.17, 0.49 | 0 |
| base-age-main | 1.24, 404.21, 402.75, 403.49, 402.38 | 0 |
| base-retry | 1.79, 403.18, 401.99, 402.17 | 0 |
| pr355-age-main | 1.3, 403.12, 402.01, 402.34, 402.12 | 0 |

## Observable results

- Away decision scans, page-retry scans, council-result scans, and council-candidate scans all refreshed at completed record boundaries. Healthy guard calls did not report watcher-down. Blocked reads retained their beacon mtime and the guard named the actual `away-decision-age` or `away-gate-council` stage.
- Concurrent duplicate watcher launches reported `already running`; the original owner remained unchanged. Every original owed wake row remained byte-for-byte present.
- Resolved page retries did not page again. Every finished council for a closed gate was recorded as closed without surfacing an obsolete ruling.
- A blocked local command notification did not refresh liveness. Its guard banner named `away-decision-age`. On release the page completed. A second actual watcher cycle did not repeat it. The older captain-held task remained held, with identical backlog bytes. See `preservation-result.json`.
- The unrepaired base reproduced stale liveness at the second and later read boundaries in both the age and retry paths. These intentional counterfactual results establish regression sensitivity.

## Existing PR #355 reconciliation

Fresh read-only GitHub requests show PR #355 OPEN, non-draft, exact head `e9bcfefb2e7fe45b209aa60111369e2c5014c46e`, mergeable state `dirty`. Its aggregate commit status is pending with no contexts and the PR reports no CI checks. Posted exact-head model reviews exist. The posted exact-head changed-area receipt explicitly says the suite is not green and is not merge clearance. Older privacy and test receipts were not reused as current clearance.

A disposable archive of that exact PR head executed the age-scan scenario using its own `bin/` code. Its stage-entry beat still leaves liveness stale after returning records within the stage. This proves a distinct within-stage residual; it does not clear PR #355 for delivery. The Main-owned original actor and private canonical gate/hold records were outside this worktree boundary and were not read or controlled. The public records are retained in `pr355-current.txt`, `pr355-metadata.txt`, `pr355-status.txt`, and `pr355-reviews.txt`.

## Targeted automated checks

Command (machine-wide admission, remote offload disabled):

```
FM_TEST_QUEUE_REMOTE_DISABLE=1 bin/fm-test-queue.sh run --label beacon-0e9a9e00-targeted -- bash -c 'bash tests/fm-watch-open-decisions.test.sh && bash tests/fm-guard-stale-banner.test.sh && bash tests/fm-watcher-lock.test.sh'
```

The decision and guard suites passed. The initial lock suite exited 1 at `test_watch_restart_replaces_term_resistant_peer`: it forced a one-second confirmation budget during a fresh watcher startup. The focused selector failed on both target and an isolated archive of the unchanged base. A diagnostic variant changing only that confirmation budget to ten seconds passed. Logs: `lock-restart-focused.log`, `base-lock-restart-focused.log`, `lock-restart-default-budget.log`.

The fixture was corrected to use that existing minimum, while preserving its one-second TERM grace, outer replacement deadline and all assertions. The complete lock suite reran through the machine-wide queue with label `beacon-lock-fixture-retest` and exited 0, including the prior startup TERM-cleanup failure. Exact command: `FM_TEST_QUEUE_REMOTE_DISABLE=1 bin/fm-test-queue.sh run --label beacon-lock-fixture-retest -- bash tests/fm-watcher-lock.test.sh`. The original failure is retained in `targeted-tests.log`; the rerun is retained in `watcher-lock-retest.log`. The intentional test edit is in `fixture-repair.patch`.

## Scope and cleanup

This is CLI behavior; the product evidence consists of guard output, page-channel output, claim records, queue rows, ownership replies, and actual process exit statuses. No browser or native UI surface was involved. All live driver children exited and their process groups were checked during cleanup. Their disposable homes and archived source were removed. The suite wrapper also finished. A final process audit found no run-owned processes and no transient worktree paths. Only the intentional test-fixture edit remains. See `cleanup.json` and `execution-status.json`.

No repository-wide suite, linter, formatter, static analysis, pipeline control, push, PR mutation, or CI phase was run. Only `tests/fm-watcher-lock.test.sh` was edited: the TERM-resistant-peer fixture now gives cold-start confirmation the arm's existing ten-second minimum instead of one second. The TERM grace, outer replacement deadline, and all recovery assertions remain unchanged. No product code was edited. Local synthetic runs do not claim real fleet, model, or GitHub delivery validation.
