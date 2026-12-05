# Watcher beacon live validation
Revision: `4cd2b1418dc143b155ca8072e3b27e375c040992`. Base: `c32c711e7da74971cd5daeeb62c8cab702822f6c`.
Test-phase verdict: no-go. The changed watcher paths pass local live validation, but two targeted suites remain red. Their failures also reproduce on the base and remain unresolved. No tracked source or test files were changed.
## Method and independent oracle
Real `bin/fm-watch.sh`, `fm-guard.sh`, `fm-afk-contract.sh`, the durable wake writer, and captain-hold CLI ran in marked disposable lab homes under the gate worktree. Synthetic task status records and council results replace real fleet data. The public status identity-reader hook pauses actual filesystem reads and returns the real file device/inode. No watcher, status-fold, or guard function was replaced.
The contract is that a completed record refreshes the beacon, while an unfinished read or page cannot do so. Each in-flight read had only its lab beacon aged by 400 seconds. The real guard used its unchanged default 300-second grace. Releasing the read must refresh before the next record or post-scan revalidation. This is controlled timestamp fault injection, not a performance measurement or a claim that each read actually took 400 seconds.
## Observed product results
| Executed watcher | Operation | Beacon ages at successive read boundaries (seconds) | Result |
|---|---|---|---|
| target-age-main | Actual status I/O | 1.6, 0.6, 0.4, 0.7, 0.8 | pass; exit 0 |
| target-retry | Actual status I/O | 0.4, 0.3, 0.1, 0.1 | pass; exit 0 |
| target-council-results | Actual status I/O | 0.4, 0.3, 0.3, 0.2 | pass; exit 0 |
| target-council-main | Actual status I/O | 0.3, 0.2, 0.2, 0.5, 0.7 | pass; exit 0 |
| base-age-main | Actual status I/O | 2.0, 403.0, 403.5, 402.4, 402.0 | counterfactual-reproduced; exit 0 |
| base-retry | Actual status I/O | 1.2, 402.5, 401.9, 402.6 | counterfactual-reproduced; exit 0 |
| PR #355 exact head | Actual status I/O | 1.4, 405.7, 401.9, 402.3, 403.0 | Existing within-stage gap reproduced; exit 0 |

Target age and council candidate runs include the next post-scan revalidation read. The beacon was fresh there after the final scan fold. Retry scans did not page resolved decisions. Council-result scans retained all closed result records and did not surface a resolved decision. Every original owed queue row remained byte-for-byte present. Concurrent duplicate watcher launches returned `already running` and retained the first owner.
While a read was blocked, the beacon mtime stayed unchanged. The real guard emitted `WATCHER DOWN` and named `away-decision-age` or `away-gate-council`. It emitted no watcher-down alarm at the target completed-read boundaries.
The page/hold run uses an actual local command notification channel, not a model or external captain notification. The first page remains blocked until released. The real guard names `away-decision-age` during its stale interval. After release, the page claim is `page-sent`. A second watcher cycle must not send it again. The older held task stays held and its backlog bytes remain unchanged. See `preservation-result.json`.
## PR #355 reconciliation
A fresh read shows PR #355 OPEN, non-draft, exact head `e9bcfefb2e7fe45b209aa60111369e2c5014c46e`, mergeable state `dirty`. Its posted commit status is `pending` with no status contexts; the PR reports no CI checks. The posted exact-head changed-area receipt explicitly says the suite is not green and is not merge clearance. Exact-head model comments exist; older privacy receipts were not reused as current clearance. Private Main gate state and its original actor were not read or controlled.
A disposable archive of the exact PR head executed the same age-scan scenario with its own `bin/` code. Its stage-entry beat leaves the beacon over grace at the second and later reads. This establishes the distinct within-stage residual; it does not revalidate or clear PR #355 for delivery.
## Targeted automated checks
- Machine-wide admission: `FM_TEST_QUEUE_REMOTE_DISABLE=1 bin/fm-test-queue.sh run --label watcher-beacon-targeted -- bash -c 'bash tests/fm-watch-open-decisions.test.sh && bash tests/fm-guard-stale-banner.test.sh && bash tests/fm-watcher-lock.test.sh'`. The decision suite completed successfully. The guard suite exited 1, so the final command was then run separately through the same queue.
- The guard failure is `test_extension_handoff_with_tagged_windows_session`: a simulated Windows session on macOS reports beacon age `unknown`. A generated selector that loads the existing test definitions and invokes only that case exits 1 on both base and target.
- `FM_TEST_QUEUE_REMOTE_DISABLE=1 bin/fm-test-queue.sh run --label watcher-singleton-targeted -- bash tests/fm-watcher-lock.test.sh` exited 1 at `test_arm_term_during_steal_waits_for_watcher_cleanup_trap`: TERM leaves the steal marker. The same single-case selector exits 1 on both base and target. No unrelated repair was applied.
- No repository-wide suite, linter, formatter, static analysis, pipeline control, push, PR mutation, or CI phase was run.
## Evidence and limits
`live-results.json` contains guard output, observed stage records, ages, duplicate-launch replies, and actual watcher exit statuses. `preservation-result.json` contains the actual page claims and channel receipt. `pr355-live/results.json` holds the exact-head counterfactual. The default-branch base failures are retained beside their target counterparts.
Initial driver attempts had an overly narrow banner assertion and a cleanup signal to an already empty macOS process group. Both were corrected in the evidence driver; failed attempt logs were retained. Product process exits are recorded separately. The page/hold scenario was rerun after the cleanup correction.
This is CLI-only behavior. JSON and CLI transcripts are the user-visible artifacts; no browser or native UI was involved. The runs prove local watcher behavior with synthetic records and controlled blocked I/O, not live fleet, model, or GitHub delivery behavior.
