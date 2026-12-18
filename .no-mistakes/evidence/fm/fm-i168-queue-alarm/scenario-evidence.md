# Queue alarm live-validation evidence

Target revision: 44156eef2f98b6d44d8bfcf1d98ad99b08403c12

## Cleanup lock regression

The driver starts the real queue CLI in a disposable one-slot spool, backdates only that private ticket past 45 minutes, observes the long-holder alarm through status, lets the command finish, and inspects the spool before another queue call can reclaim a stale lock.

- Parent revision: lock-release-before.log records RESULT: FAIL lock-left with the exited wrapper's owner record.
- Target revision: lock-release-after.log records an absent lock immediately after cleanup, a removed ticket, a pruned alarm, and a successful following run under Bash 3.2.
- Modern-shell coverage: lock-release-after-bash5.log records the same passing result under Bash 5.3.15.

## Product behavior coverage

fm-test-queue-rerun.log is the completed direct Bash 3.2 run of tests/fm-test-queue.test.sh (exit 0, 5m14.201s). Its scenarios drive the real CLI against private spools. They cover long-holder and saturation thresholds, deduplicated spool and stderr notifications, no signalling of holders, alarm pruning, busy-lock read-only status, FIFO and slot admission, signals, wait bounds, and workload cleanup.

The first full-suite attempt stalled once in test_record_signals_and_leaves and was stopped; fm-test-queue.log and stalled-waiter.sample.txt preserve that attempt. The unchanged scenario then passed against base 1e0e5f0e and three independent target fixtures (signal-case-base.log, signal-case-target.log, signal-case-target-repeat2.log, and signal-case-target-repeat3.log), and the fresh full-suite rerun passed. The one-time stall is reported as a non-reproducing flake warning, not hidden.

fm-test-run-queue.log contains the two unchanged test functions selected from tests/fm-test-run.test.sh that invoke the real queue: broad selection admission and portable offload/local JSON behavior. The temporary selector file was removed by its shell trap.

No UI surface changed; CLI transcripts and persisted-spool observations are the relevant product evidence.
