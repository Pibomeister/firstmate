# Kimi delivery confirmation — round 3

The seven scoped live scenarios passed on the real Kimi Code CLI 2.8.0, through guarded named Herdr labs. This run used private HOME directories before Herdr started, and verified the public spawn's Treehouse pool stayed inside the worktree. No source or test files were changed.

## Scope and environment

Target: `eb0827f52c1ac01ced1fcf428937b76f21ca797f`. Base: `ffc1f3793e7e6dca9019b04518b09c7fa6ec7b24`.

The official Kimi 2.8.0 binary was downloaded inside the worktree. Its SHA-256 matched the official manifest: `1c16e82158cf71922f6c3441489437722f2705a7ae37f5c1df309c1a6d94808b`.

Real Kimi rendered each scenario in a measured 54-column by 39-row Herdr pane. The helper's viewer attached with a nonzero terminal grid. Every Herdr operation went through `bin/fm-herdr-lab.sh` on a unique `fm-lab-*` session. The helper-owned private XDG fixtures and their tripwires isolated the operator fleet.

The model alias was `kimi-code/k3.1-pro`, pointed at a localhost OpenAI-compatible provider emulator with a synthetic key and fixed response. The provider held the reply for ten seconds to preserve the zero-context delivery frame. This verifies local CLI transport and rendering. It does not verify the managed K3.1 service or model interpretation of the brief.

## Scenarios

| Action | Observable result |
| --- | --- |
| Leave a fresh Kimi ready pane without submitting a pointer | Gate returned 1; the model notice and zero-context footer did not count as delivery. |
| Type a pointer without pressing Enter | Real composer read pending; gate returned 1. |
| Submit a pointer after the 20-second deadline while a backend read is delayed | Submission began at 21.105 seconds; the real capture returned and the gate refused at 24.500 seconds. |
| Submit through the real shared Herdr submit interface | Gate returned 0 in 1.085 seconds after submission completed; context still read 0%. |
| Wait for a completed turn with a wrapped nonzero context cell | Confirmation returned 0. |
| Exit a fresh zero-context Kimi before delivering a pointer, then echo a pointer from zsh | Composer read empty, but delivery returned 1. |
| Invoke the public `bin/fm-spawn.sh` command with a private home and in-worktree pool | Spawn exited 0, persisted Herdr/model metadata, and the real Kimi pane rendered the pointer and local provider response. |

`round3-final-live-matrix.json` records exact statuses and timings. The live driver executes this revision's gate functions with the real backend and composer libraries. The delayed-read scenario injects latency before the real Herdr read; it does not substitute a captured frame or replace the classifier. The public-spawn driver separately executes the complete public entrypoint.

## Fixture regression and baseline checks

The base refused the recorded chevron echo and the four-point-star variant, while the target accepted both. Both revisions accepted the legacy sparkle. `round3-fixture-red-green.json` records the executed exit statuses. These fixture checks are deterministic regression evidence; they are not live proof that Kimi generates every glyph variant.

Both full targeted suite files were admitted through `bin/fm-test-queue.sh`. They used Bash 5.3.15. The Kimi suite used a workspace-local Python 3.12.12 for tomllib. Remote offload was disabled because the workspace boundary does not permit remote snapshot writes. No broad repository suite, lint, formatter, pipeline control, push, PR, merge, or CI action was run.

## Visual evidence

`round3-terminal-evidence.html` presents the actual terminal captures with preserved text and spacing. It is a rendered HTML evidence artifact, not a native screenshot. A screenshot attempt used a named Chrome bridge with a workspace-local home/profile. The bridge did not become ready within 15 seconds. The named session was stopped successfully. No screenshot is claimed.

## Isolation and cleanup

The public-spawn preflight obtained and returned a real Treehouse lease whose path was inside this worktree. The real spawned worker also stayed inside that pool. Its clean lease was returned without force. Both drivers awaited their work, tore down their named Herdr sessions, cleaned up their helper-owned private XDG fixtures, and stopped and joined their local HTTP provider servers. Their exit statuses were 0.

Previous-round external artifacts were left untouched. This run did not attempt their removal or repeat those preliminary setups.

## Final result

Both queued targeted suites exited 0. All seven live scenarios passed. The base/target fixture replays reproduced and closed the glyph regression. The optional screenshot attempt failed at bridge startup; the HTML view and actual terminal captures remain available. `round3-child-exit-statuses.json` retains the child outcomes. No product or test changes were needed.

All run-owned Herdr labs, viewer processes, fixture servers, localhost providers, browser work, and required suites completed or stopped. The disposable `.validation/` tree was removed after the suites finished. A final scoped process and Git-status check is retained in `round3-cleanup.json`.

**Test-phase verdict: go.** This verdict covers the local CLI and backend behavior described above. Other pipeline phases remain with the outer executor.
