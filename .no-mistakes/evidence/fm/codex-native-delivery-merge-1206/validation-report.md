# Codex native Stop validation

Validated revision: `8734f49e1d11759dda5b14d85dcbce71d9fa157e`.

The local test phase passed. The real installed Codex 0.174.0 TUI registered through the tracked native SessionStart hook, parked through asynchronous Stop, accepted typed input without Escape, and received a synthetic authenticated-check wake through the real watcher and native queue command. The model ran the drain, acknowledged the exact sequence and recovery generation, and Stop re-armed a replacement watcher. The durable queue was empty and no fallback latch appeared.

## Evidence and independent expectations

- `native-registration.json`: vendor transcript identifies `codex-tui` and CLI 0.174.0; registration matches that thread and the actual TUI PID. The park receipt is waiting and a watcher exists. Oracle: the requested supported installed version must enter native mode.
- `native-events.jsonl`, `native-parked.txt`, `native-wake.txt`: actual model/tool conversation and terminal output. A typed message completed while the original park stayed alive. A later check emitted `NATIVE_REAL_WATCHER_1206` and native queue delivery started a new model turn without typed input. Oracle: asynchronous parking must allow input and deliver a real watcher event without a foreground checkpoint.
- `native-after-wake.json`: zero pending queue bytes, no fallback, and a different waiting park PID after acknowledgement. Oracle: acknowledgement consumes the presented wake and the next Stop re-arms supervision.
- `native-lower-bound.txt`, `lower-bound-state.json`: real workspace-local vendor Codex 0.162.0 returned capability exit 1 and created no native registration or park. Oracle: lower supported boundary is 0.163.x.
- `native-prerelease.txt`, `prerelease-state.json`: real workspace-local vendor Codex 0.174.0-alpha.17 returned capability exit 1 and created no native registration or park. Oracle: prereleases are ineligible even within the supported minor range.

## Targeted automated regression

`bin/fm-test-queue.sh run -- bash tests/fm-codex-stop-park.test.sh` completed with exit 0. The queue selected `hetzner-test` and verified its source snapshot. The colocated suite covers opt-in, version boundaries, malformed versions from the recorded review decision, single-flight parking, claim handoff, delivery failure fallback, final queued-result delivery, repeated arm failure, watcher owner death, and retained quiet boundaries. This suite uses a fake Codex boundary and fixture delegates; its results are automated test evidence, not native live execution. `stop-park-tests.log` retains the result; `test-command-result.json` records the exit status.

## Isolation and limits

The native lab used a marked disposable FM_HOME, private CODEX_HOME with the existing login staged privately, and a 120x40 terminal on a private tmux socket. All scenario files were created under the gate worktree. A temporary primary marker admitted the tracked hooks there; the lab lock was seeded to the actual TUI PID. Full startup digest execution remained gate-refused. No live fleet home, default tmux server, global configuration or production credential store was changed.

Stable vendor 0.175.0 is not published in the npm registry (exact lookup returned E404; see `vendor-version-availability.json`). Malformed three-component spellings cannot be obtained as authentic vendor binaries without substituting the version boundary. Their rejection, including trailing-dot and leading-zero forms, is covered by the automated matrix only. No native live claim is made for those inputs.

Push, PR, CI, guarded merge and main-session adoption were not executed in this test phase. The outer executor must perform the authorized delivery sequence; the verified main session must then perform guarded adoption and observe its real wake after merge.

No source or test repair was needed. `native-exit-process-check.json` and `teardown.json` record disposable-process cleanup. Native evidence is CLI output and persisted protocol state; this change has no visual-layout surface.
