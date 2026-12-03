# Kimi delivery confirmation — round 2

The corrected delivery gate refused a pointer submitted after 20 seconds. All seven scoped live product checks passed on real Kimi Code CLI 2.8.0 and guarded named Herdr labs. This report also records a test isolation breach in two preliminary public-spawn attempts. They created external Treehouse pool copies and inherited the normal Kimi configuration. The final public-spawn repeat used a private HOME, a verified in-worktree pool, and a localhost provider.

## Revision and scope

- Branch: `fm/fm-kimi-280-herdr-delivery-confirm`.
- Base: `ffc1f3793e7e6dca9019b04518b09c7fa6ec7b24`.
- Target: `eb0827f52c1ac01ced1fcf428937b76f21ca797f`.
- Test phase only. No pipeline control, lint, formatter, push, PR, merge, or CI action.
- No intentional product or test source changes.

## Live evidence

The normal isolated probes used the real native Kimi 2.8.0 binary, checksum `1c16e82158cf71922f6c3441489437722f2705a7ae37f5c1df309c1a6d94808b`, verified against the official version manifest. Each pane was 54 columns by 39 rows, measured through Herdr's layout interface. The helper attached its own nonzero-grid viewer. Every Herdr command used `bin/fm-herdr-lab.sh`; no default fleet pane received an operation.

The provider was a localhost OpenAI-compatible emulator with a synthetic key and fixed reply. The configured alias was `kimi-code/k3.1-pro`; this does not validate the managed K3.1 service, production credentials, or model interpretation of the brief. The emulator held the reply for ten seconds so zero-context echo recognition could be observed.

| End-user action | Observable result | Evidence |
| --- | --- | --- |
| Leave a fresh Kimi pane without a submitted pointer | Gate returned 1 after 19.93s | `round2-drop-ready.pane`, `round2-live-transcript.log` |
| Type the pointer without pressing Enter | Real shared classifier read pending; gate returned 1 | `round2-pending.pane`, `round2-live-transcript.log` |
| Submit the pointer at 21.14s while a real backend capture is delayed | The capture returned at 24.54s and the gate returned 1 | `round2-late-submitted.pane`, `round2-live-transcript.log` |
| Submit through the real shared Herdr submission path | Gate returned 0 in 1.10s; the wrapped footer still read context 0% | `round2-delivered-submitted.pane` |
| Wait for the turn to finish and the footer context to become nonzero | Confirmation returned 0 with the wrapped nonzero context | `round2-delivered-done.pane` |
| Exit Kimi before pointer delivery, then echo a pointer from a real zsh prompt | Composer read empty, but gate returned 1 after 19.93s | `round2-dead-before-delivery-shell.pane`, `round2-dead-before-delivery-results.json` |
| Run the public worker-spawn command with private HOME and an in-worktree pool | Spawn exited 0, persisted backend/model metadata, and Kimi rendered the pointer and local provider reply | `round2-public3.stdout.log`, `round2-public3.meta`, `round2-public3-submitted.pane`, `round2-public3-provider-requests.jsonl` |

The delayed-read scenario adds latency at the real backend transport boundary, then performs the real Herdr pane read. It does not replace the capture or classifier with a canned result. Python monotonic time measured submission and completion. The acceptance deadline includes the blocked read: a read may finish after the deadline, but late evidence must never be accepted.

The component probes execute this revision's Kimi gate functions with its real backend and composer libraries. The public-spawn scenario separately executes the complete `bin/fm-spawn.sh` entrypoint.

## Targeted regression checks

- Composer suite: completed with exit 0 through the machine-wide queue using `/opt/homebrew/bin/bash` (Bash 5.3.15).
- Kimi suite: completed with exit 0; the machine-wide queue runs it locally with a workspace-installed Python 3.12.12, because the system Python 3.9 lacks tomllib.
- Failing-first fixture execution: the base gate refused recorded chevron and synthetic four-point-star echoes, while the target accepted them. Both accepted the legacy sparkle. `round2-failing-first-fixtures.json` records actual exit statuses. These are fixtures, not live Kimi glyph-generation evidence.
- The initial `/bin/bash` composer suite stopped on an existing unrelated multiword Claude titled-composer case. Targeted repeats reproduced that Bash 3.2 failure in both C and en_US.UTF-8 locales. The Bash 5 full suite passed; no unrelated composer repair was made.
- The previous round's remote hetzner-test startup failure was not rerun. The current workspace boundary prohibits creating its remote snapshot, so all queued runs explicitly disabled remote offload. The local verified-launch case passed. No remote-host repair or remote green result is claimed.

## Setup attempts and boundary breach

An initial lab split produced 85 columns. That run was interrupted; helper teardown and fixture cleanup both exited 0. A second setup attempt refused an already marked lab home before starting a session. The corrected lab measured exactly 54 columns.

The first shell-fallback probe ran after a pointer had already been accepted and a turn had completed. Its gate returned success because valid delivery evidence existed. That setup did not test pointer loss. The final shell-fallback probe used a fresh zero-context Kimi that exited before receiving any pointer, and passed. Both attempts remain in the evidence.

Two preliminary public-spawn attempts inherited the real HOME in the Herdr pane's shell. The caller's TREEHOUSE_ROOT and a caller-side wrapper did not govern `treehouse get` run inside that interactive shell. They created disposable copies at:

- `~/.treehouse/public-project-3b9bb6/1/public-project`
- `~/.treehouse/public2-project-5141f2/1/public2-project`

The first preliminary spawn passed and its lease was returned. Its Kimi TUI used the normal K3.1 configuration. The second preliminary spawn failed closed with unconfirmed delivery and retained a slot claim; its cleanup guard refused an outside-worktree operation. Neither is used as the final isolated public-spawn proof. No credential store was edited, signed in, or signed out. Normal Kimi session activity may have written outside this worktree. No claim is made that these preliminary attempts met the requested isolation boundary.

The final repeat committed `root = "."` in the disposable project's Treehouse config, performed and returned a real in-worktree preflight lease, and set a private HOME before the Herdr server started. The final worker path and provider request prove the intended isolation. Its lab, provider, viewer, and fixture completed teardown, and its clean worktree lease was returned without force.

The two external preliminary pool copies were not deleted because such writes exceed the current workspace authority. A bounded cleanup decision is required; this phase does not authorize itself to delete them.

## Visual evidence

`round2-terminal-evidence.html` presents the actual captured terminal text. A named browser session with a workspace-local HOME/profile attempted to open it for a screenshot. The bridge failed to start within 15 seconds. The named session was stopped with exit 0. No native screenshot is claimed.

## Final cleanup

Both required queued suites completed with exit 0 on their stated runtimes. All seven final live results passed. The initial setup failures and the superseded shell probe are retained rather than presented as product failures. `round2-child-exit-statuses.json` records actual child exit statuses.

All run-owned lab sessions, viewers, private fixture servers, provider HTTP servers, and named browser work have completed or been stopped. The second preliminary driver was terminated only after its lab and fixture cleanup had completed; its remaining in-process HTTP server was stopped with that process. No run-owned background process is left intentionally running.

The first local cleanup encountered read-only fixture Git directories. Only directories inside the owned `.validation/` tree were made writable, then removal succeeded. The local `.validation/` tree and the temporary root `treehouse.toml` were removed; final `git status --short` was empty. A final scoped process check found no run-owned lab, Kimi, driver, or browser process. Intentional product and test source changes: none. The two preliminary external pool copies were left untouched after the isolation failure was understood. Their removal requires authority outside this phase's workspace boundary.

**Phase result: no-go for the test-isolation cleanup decision.** The product behavior evidence is green. This hold concerns the testing procedure's boundary breach and its residual external artifacts, not a demonstrated Kimi implementation defect.
