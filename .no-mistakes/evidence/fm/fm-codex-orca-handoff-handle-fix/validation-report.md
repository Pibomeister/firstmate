# Codex/Orca handoff validation

Test verdict: **go**. All live scenarios and final targeted suite runs passed against the installed Orca server and Codex CLI in disposable lab homes. Two legacy test fixtures were repaired. Earlier intermittent test failures remain documented below. This report covers the Test phase only.

Revision: `0fd53ce5bec0762ddf943ca04c0efa83c023a22a`, with test-fixture repairs left in the worktree.

## Live receipts

| Scenario | Observable result | Evidence |
| --- | --- | --- |
| Strip the handle or both Orca markers | Target resolves the actual terminal and `orca`; the base revision refuses | [target](live-discovery-guards.txt), [base](base-stripped-discovery.txt) |
| Conflicting handle, Zellij, or unreadable profile | Both resolvers return 3 with no fallback endpoint | [discovery transcript](live-discovery-guards.txt) |
| Launch and acknowledge a Codex successor through a shared daemon | Empty Orca markers at ack entry; native successor owns the lock, with the daemon recorded separately; lab startup completes | [ack entry](real-ack-environment.txt), [events](shared-handoff-and-refusal-events.log), [completion](shared-handoff-successor.txt), [independent hash and receipt check](handoff-receipt-check.json), [startup](shared-successor-after-start.json) |
| A peer tool shell descends from another terminal's shared daemon | No-nonce discovery refuses instead of selecting the ancestor terminal | [probe](daemon-live-probe.txt), [ancestor terminal](guard-server-terminal.json) |
| Wrong digest or conflicting handle | Ack rejects; prior lock, sidecar and lease remain unchanged | [probe](daemon-live-probe.txt) |
| Orca metadata becomes unavailable during publication | Transfer refuses and preserves the prior lock, sidecar and lease | [outage](daemon-late-outage.txt), [probe](daemon-live-probe.txt), [before](daemon-before-refusals-session.txt), [after](guard-after-refusals-session.txt) |

The live runs used real Orca headless terminals and Codex 0.172.0. A real Codex app-server listened on localhost. Claims and leases used disposable synthetic lab data. Portable suites use external-boundary fakes and are separate from these live receipts.

## Targeted checks and repairs

The scoped suites are `fm-successor-endpoint`, `fm-backend-orca`, `fm-handoff-launch`, `fm-handoff-launch-runtime`, `fm-session-lock-ancestry`, and `fm-daemon`. Full files ran through `bin/fm-test-queue.sh`; single-case diagnostic selectors ran directly.

The standalone ack fixture now skips waiting for a completion record that its fixture never creates. The runtime-choice fixture now supplies the launch-bound terminal, process sweep and trusted Codex identity required by the new contract. Failure diagnostics include the launcher's wire events. See [the fixture patch](test-fixture-fixes.patch).

The Orca-card timing assertion failed in two earlier attempts. Its limits remain unchanged. The repaired runtime-choice fixture also failed an intermediate full run, then passed its isolated case and final full confirmation. The original rejection cause in that intermediate run is unconfirmed because its diagnostic omitted the launcher events. Both final full suites exited 0. These intermittent failures remain warnings; their logs are retained as `fm-backend-orca.log`, `backend-timeout-retry.log`, and `runtime-full-rerun.log`.

Final check exits are recorded in [verification-results.json](verification-results.json).

## Teardown

[The cleanup receipt](live-process-cleanup.json) confirms that the live servers and their captured descendants have stopped. The lab startup child also completed with exit 0: [result](lab-startup-child-result.txt). The disposable worktree lab profiles, credentials, caches and generated fixtures were removed: [cleanup receipt](worktree-lab-cleanup.json). Only the two intentional test-file changes remain: [status](final-worktree-status.txt). Recorded [driver sources](validation-drivers/README.md) exclude credentials, caches and runtime databases.
