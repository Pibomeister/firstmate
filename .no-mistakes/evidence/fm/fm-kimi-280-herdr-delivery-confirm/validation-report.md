# Kimi brief-pointer delivery validation

The delivery recognizer works against real Kimi 2.8.0 and 2.8.1 narrow terminals. The test phase returns **no-go** because the required 20-second acceptance boundary is not enforced. A valid pointer sent after 23 seconds was accepted at 30.058 seconds. The public worker-spawn command also passed on an isolated Herdr session with real Kimi 2.8.0 and a localhost synthetic provider.

## Scope

- Branch: `fm/fm-kimi-280-herdr-delivery-confirm`.
- Base: `ffc1f3793e7e6dca9019b04518b09c7fa6ec7b24`.
- Target: `961954990069bdd0076538416c4182bb06fc2a49`.
- Test phase only. No pipeline control, push, PR, merge, CI, lint, or formatting phase was run.
- The timing and individual gate probes load the executable Kimi gate functions from this worktree's `bin/fm-spawn.sh` and use real backend adapters and real Kimi TUIs. A separate final scenario executes the complete public `bin/fm-spawn.sh` command with real Treehouse, Herdr, and Kimi.

## Live observations

All Kimi homes, configuration, briefs, downloaded binaries, and test project material were disposable. The private tmux grids were 54 columns by 30 rows. The Herdr worker pane was 54 columns by 39 rows, measured through the real pane-layout API. The tmux socket was `.validation/k.sock`; no default tmux server was used. The local provider implemented the documented OpenAI streaming boundary and returned synthetic text. No managed model, real credentials, or model reasoning was exercised.

| Scenario | Observable result | Evidence |
| --- | --- | --- |
| Kimi 2.8.0 submits a brief pointer in a narrow pane | Real `❯` transcript echo, empty composer, wrapped `context: 0%`; gate returned 0 in 5.527s | [capture](kimi280-live-submitted.pane), [transcript](kimi280-live-transcript.log) |
| Kimi 2.8.1 submits a brief pointer in a narrow pane | Same local gate passed while context was 0%; provider request arrived and synthetic reply rendered | [capture](live-submitted.pane), [transcript](live-transcript.log), [request](local-provider-requests.jsonl) |
| No pointer is submitted | Gate refused, return 1; no false confirmation from the `✦` notice | [ready capture](live-ready.pane), [result](live-results.json) |
| Pointer stays typed and unsent | Composer read pending and gate refused, return 1 | [pending capture](live-pending.pane), [result](live-results.json) |
| Kimi exits to a real zsh with a `❯` prompt | Shell-echoed pointer below the old footer did not confirm; composer read empty and delivery returned 1 | [capture](live-dead-shell.pane), [result](live-dead-shell-result.json) |
| Confirmation arrives after the 20-second boundary | **FAIL:** pointer send began at 23.194s; gate returned success at 30.058s | [transcript](late-driver.log), [result](late-kimi280-live-results.json), [transport](gate-transport-34870.log) |
| Public Kimi worker spawn on Herdr | **PASS:** public spawn exited 0 with real Kimi 2.8.0, model alias `kimi-code/k3.1-pro`, backend Herdr, and `yolo=off`; local provider receipt and reply were observed | [spawn output](public-spawn.stdout.log), [result](public-spawn-result.json), [capture](public-spawn-submitted.pane), [metadata](public-spawn.meta) |
| Isolated Herdr zero-context gate probe | **PASS:** real shared submit returned empty; actual Kimi delivery gate returned 0 while the wrapped footer still read 0% | [capture](herdr-live-submitted.pane), [result](herdr-live-result.json), [layout](herdr-pane-layout.json) |

Refusal-only assertions for dropped and pending input passed. Their measured completion times were 96.354s and 125.972s, respectively. They do not establish a 20-second wall-clock limit; that boundary is the separate failing scenario.

## Deadline failure

The oracle is the author's explicit requirement to keep a strict 20-second fail-closed delivery gate. The plausible wrong behavior is accepting a pointer that only appears after that deadline. That behavior occurred on the real product.

`kimi_wait_for_delivery` at `bin/fm-spawn.sh:6872` limits polling attempts. Forty iterations with 0.5-second sleeps are a nominal sleep budget, not an elapsed deadline. Capture and composer checks add time. This loop is unchanged from the base commit; the change preserves its constants but does not satisfy the strict elapsed-time requirement under load.

The clean delayed-input probe used no delivery poll or interval overrides. Python's monotonic clock measured command execution. The transport log records its first real history read at shell second 0, and its final visible-pane read at second 28. It performed 11 history reads before accepting; setup time cannot explain acceptance after 20 seconds. The host was heavily loaded, so the result should not be presented as normal spawn latency. It does prove that slow reads can extend the acceptance window.

A repair should reject confirmation observed after the elapsed deadline, including time spent capturing and classifying the pane. No production-policy repair was applied in this test phase.

## Targeted tests and failing-first proof

- `bin/fm-test-queue.sh run -- bash tests/fm-composer-lib.test.sh`: exit 0. Includes the captured wrapped-footer matrix and typed-input refusal across backend capability profiles.
- First queued Kimi-suite attempt offloaded to `hetzner-test`: exit 1 at the existing verified-launch assertion. That assertion discarded the spawn's diagnostic. The one intentional test-file edit now includes that output in the failure label.
- First forced-local Kimi-suite attempt: exit 1 because the available Python 3.9 lacked `tomllib`. Python 3.12.12 was downloaded under `.validation/` using `uv python install --install-dir ... --no-bin --no-registry`; no global interpreter or configuration was changed.
- `FM_TEST_QUEUE_REMOTE_DISABLE=1 PATH="$PWD/.validation/bin:$PATH" bin/fm-test-queue.sh run -- bash tests/fm-kimi-harness.test.sh`: exit 0.
- Failing-first reproduction: archived the base revision into `.validation/base`, supplied the current recorded captures and selected existing `test_kimi_280_echoed_pointer_confirms_delivery`, then ran it. It exited 1 with `kimi brief pointer delivery was not confirmed`. The target's corresponding tests passed in the local suite. This is a fixture regression, not live Kimi evidence.
- `test_kimi_280_echoed_pointer_confirms_delivery` covers real-recorded `❯` and a synthetic `✦` variant; existing compatibility cases cover `✨`. The nonzero wrapped-footer and fail-closed fixture cases also passed. Fixture results are not labeled live.
- A focused queued remote startup recheck was canceled before admission (exit 143); five earlier tickets were waiting. It executed no test. The original remote-only startup failure was not diagnosed, and is not claimed fixed by the local rerun.

Full logs are retained: [composer](composer-tests.log), [initial offload](kimi-harness-tests.log), [missing local Python](kimi-harness-local.log), [local suite](kimi-harness-python312.log), [base regression](base-regression-red.log), [canceled recheck](queued-launch-recheck.log).

## Real Herdr execution and isolation

The initial workspace-only XDG preparation refused because that tree had no running default session. This was resolved through the helper's supported **ephemeral test-toolchain fixture**, under the prompt's temporary/cache exception. No operator configuration was changed.

`bin/fm-herdr-lab.sh fixture create|apply|start|check` created and proved a private XDG fixture. `provision` performed its own prepare step for each named `fm-lab-*` session. `viewer start` attached the helper's real nonzero-grid pty. Pane split/resize operations established an actual 54-column pane. Every Herdr operation, including backend adapter calls, passed through `fm-herdr-lab.sh run`, which supplied the explicit named session. A thin CLI wrapper routed calls to the real helper; it supplied no canned responses.

The component probe used real Kimi 2.8.0 and the actual shared Herdr submit path, followed by the actual delivery gate. Its capture shows `❯ Read the brief at`, an empty box, and a wrapped `context: 0%` cell. Delivery returned 0 in 6.91s.

The final end-user scenario used the public command:

```sh
bin/fm-spawn.sh nm-kimi280-full-59391 <disposable-project> \
  --mode local-only --yolo off --harness kimi \
  --model kimi-code/k3.1-pro --backend herdr
```

It used a `bin/fm-lab-home.sh create` marked home and a brief scaffolded with `bin/fm-brief.sh --mode local-only --herdr-lab`. Treehouse leased a real worktree of a small disposable local repository. The native Kimi 2.8.0 binary was selected on PATH. The model alias `kimi-code/k3.1-pro` was explicitly configured to the localhost synthetic provider; this does **not** establish managed K3.1 model behavior or production credentials. The fixture's local-only delivery contract published nothing and did not change the source change's outer no-mistakes delivery requirement.

The command printed `spawned ... harness=kimi ... mode=local-only yolo=off ...`, exited 0, persisted the expected model/backend metadata, and the real worker TUI rendered the submitted absolute launch-brief pointer and `LOCAL_HERDR_REPLY_OK`. The synthetic provider supplies a fixed reply; this validates brief delivery and the CLI/backend path, not model interpretation of the brief. The actual pane-layout API reported a 54x39 worker pane.

Both successful Herdr scenarios completed helper `teardown` and `fixture cleanup` with exit 0. The full-spawn Treehouse lease was returned without force, exit 0. Viewers, session servers, Kimi children, private fixture default servers, and local HTTP providers were stopped. The operator's live default session and fleet panes received no lifecycle operations.

One setup attempt called explicit prepare followed by provision, which attempted prepare again and refused the existing tripwire; its cleanup succeeded. A full-spawn setup attempt was stopped by an overly strict wrapper that rejected the initial session-status read; the wrapper was corrected to pass that read through the same real named-session helper and the complete command was re-driven successfully. These setup attempts are retained under `attempt1-*` and are not product failures.

## Evidence and cleanup

[Terminal capture HTML](live-terminal-captures.html) presents the real captured TUI text, including the late accepted echo. This is a rendering of captures, not a native screen recording. Screenshot capture was attempted with a separate named `chrome-devtools-axi` session and workspace-local browser profile. Bridge startup failed at both 30s and 60s; the named session was stopped after each attempt. No screenshot is claimed.

Kimi 2.8.0 was downloaded from the official release endpoint. Its SHA-256 matched the official manifest: `1c16e82158cf71922f6c3441489437722f2705a7ae37f5c1df309c1a6d94808b` ([record](kimi280-binary-checksum.txt)). The existing installed CLI reported 2.8.1. Provider configuration followed the official [providers documentation](https://moonshotai.github.io/kimi-code/en/configuration/providers.md).

Early probe setup failures are retained under `attempt1-*`. They include a function-loader error and a shell-driver assertion that demanded an incidental empty verdict before the shell had settled. Both were corrected and re-driven. The first late-input attempt required a second Enter and accepted at 119.908s; the clean repeat accepted at 30.058s and is the cited failure.

All run-owned tmux and Herdr sessions, viewers, private fixture servers, local API servers, and queued checks have completed or were stopped. The public-spawn worktree was clean and its HEAD was present in the disposable fixture main branch before removal. Its lease returned without force. Owned runtime launch caches are absent. The complete `.validation/` tree was removed, after making only its read-only fixture directories writable. Evidence is retained here. Only the intentional one-line test-diagnostic improvement remains in the source worktree. See [cleanup checks](cleanup-checks.json) and [actual child exit statuses](check-exit-statuses.json).
