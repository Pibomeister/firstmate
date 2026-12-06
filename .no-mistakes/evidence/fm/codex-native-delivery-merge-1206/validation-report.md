# Codex native Stop: test-phase evidence

The test phase passed at `d06b10b07a0b5670e8a7fc653d6ff3d6c062afcf`, relative to `6a38526794afd8e2acb30eb09f10237c84da797e`. Real Codex TUIs accepted 0.163.0 and 0.174.0, and excluded 0.162.0 and 0.174.0-alpha.17 from native park. The installed 0.174.0 TUI handled a synthetic watcher wake without keyboard input. Publication, guarded merge, Main adoption, and Main's post-merge wake remain with the outer executor.

## Native observations

| Operator action | Observed result | Evidence |
|---|---|---|
| Start installed 0.174.0 with native tracked hooks and the park opt-in | Native `codex-tui` SessionStart registered session `01a24a8b-5186-7f00-874a-a35f617704a3` against native PID 70452 | `all-native-session-metadata.json`, `native-session-registration.txt` |
| Finish the initial model turn | Asynchronous Stop recorded `waiting`, kept a live watcher, and allowed the TUI to idle without a foreground checkpoint or fallback latch | `native-start-and-park.txt`, `native-async-park.json` |
| Trigger a registered custom watcher check while the TUI is idle | Real watcher queued `LAB_NATIVE_QUEUE_0174 synthetic custom check completed`; real `codex queue` reached the TUI; the model drained first, recorded the event, and ran the exact acknowledgement with recovery generation `58146.1796547056.EhbwQ3` | `native-queued-wake-transcript.txt`, `native-session-events.json`, `native-handled-wake.txt` |
| Let the woken turn finish | Durable queue was empty and a replacement asynchronous Stop owner recorded `waiting`, without a fallback latch | `native-queue-after-ack.txt`, `native-rearmed-park.json` |
| Start genuine workspace-local 0.163.0 | Native SessionStart registered the new TUI; asynchronous Stop recorded `waiting` | `control-0163-transcript.txt`, `control-0163-registration.txt`, `control-0163-park.json` |
| Start genuine workspace-local 0.162.0 | Native SessionStart ran, but no native park registration or record appeared; the legacy detached watcher path remained selected | `lower-0162-transcript.txt`, `lower-0162-state.txt` |
| Start genuine workspace-local 0.174.0-alpha.17 | No native park registration or record appeared; the legacy watcher path remained selected | `prerelease-transcript.txt`, `prerelease-state.txt` |

No terminal input was sent between triggering the 0.174.0 custom check and observing the handled wake and replacement park. The next keyboard input was `/quit` during teardown. These are local isolated product results with synthetic watcher data, not Main or production validation.

## Focused regression command

`bin/fm-test-queue.sh run --label codex-native-stop-targeted -- bash tests/fm-codex-stop-park.test.sh`

Exit status: 0. The machine-wide queue initially attempted its configured remote preparation. Its slow rsync child was stopped; the wrapper reported local admission and completed the suite locally. See `colocated-tests.log`.

The suite exercises registration/capability for the supported endpoints, rejection of lower/upper/prerelease/malformed forms (including trailing dot and leading zeros), opt-in behavior, single-flight and re-arm races, queue-delivery fallback, final queued-result delivery, repeated arm failure, owner death, and retained quiet boundaries. Its compiled Codex stand-in is fixture evidence, not native CLI live evidence.

Stable 0.175.0 was unavailable: `npm view @openai/codex@0.175.0 dist.tarball --json` returned E404. The registry version inventory confirmed no such stable release. Authentic malformed-version binaries were not available. Those cases remain fixture-tested only; see `version-evidence-scope.json`. Supplying genuine native executables reporting those versions would permit additional native runs.

## Reproduction and isolation

- Minted `.validation-native/home` with `bin/fm-lab-home.sh create`, then populated it using `git archive HEAD`. Initialized only that disposable nested repository, with no remote. `cmp bin/fm-codex-stop-park.sh .validation-native/home/bin/fm-codex-stop-park.sh` returned 0.
- Used a private `CODEX_HOME` under `.validation-native/codex` with copies of the existing config and authentication, plus a lab-only trusted project entry. Used a private empty `GH_CONFIG_DIR`. Accepted hook trust only within that disposable Codex home. Execution approval policies were inherited unchanged.
- Launched each real TUI through `bin/fm-lab-home.sh tmux <lab-home> new-session -d -s <primary|control|lower|prerelease> -x 140 -y 45 -c <lab-home>`, with `FM_HOME`, `CODEX_HOME`, and `GH_CONFIG_DIR` bound to the lab. Cleared inherited gate markers, fleet path overrides, task markers, and Codex session IDs. Used `codex --no-daemon --no-alt-screen --enable hooks <bounded lab prompt>`. Older/prerelease executables came from workspace-local npm packages installed with `--ignore-scripts --no-save --no-audit --no-fund`.
- Used the unmodified tracked SessionStart and Stop hooks. The only synthetic source was `state/native-queue.check.sh`, registered with `FM_HOME=<lab-home> <lab-home>/bin/fm-check-register.sh native-queue`. It emitted once when `state/lab-trigger` appeared. Removed the lab's `.last-check` to make the registered check due.
- A copied plugin emitted one unrelated hook-content trust warning after the 0.174.0 wake. The tracked Firstmate Stop hook still re-armed successfully. No plugin or approval policy was modified to satisfy the check.
- Stopped each native TUI with `/quit` on its private socket. Explicitly stopped the legacy lab watchers with `FM_HOME=<lab-home> <lab-home>/bin/fm-watch-arm.sh --stop`. Verified no private tmux session or disposable-path process remained, then ran `bin/fm-lab-home.sh teardown` and removed `.validation-native`.

No source or test fixes were needed. Final `git status --short` was empty, `git diff --exit-code` returned 0, and HEAD remained the target revision. No gate control, push, PR, CI, merge, deployment, sign-in, or Main activation was performed. All started command sessions completed. Evidence remains only in the assigned evidence directory.
