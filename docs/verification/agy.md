# Verification: the agy (Antigravity CLI) full harness adapter

Active empirical facts for firstmate's agy adapter.
The skill tree rooted at [`.agents/skills/harness-adapters/SKILL.md`](../../.agents/skills/harness-adapters/SKILL.md) owns the operating facts through [`references/harness/agy.md`](../../.agents/skills/harness-adapters/references/harness/agy.md); this record owns how they were established and what is still unproven.

## Subject

| Field | Value |
|---|---|
| Version | `agy 1.2.0`; the send-confirmation timing below was re-measured on `agy 1.2.1` (2026-09-12) |
| Verified | 2026-09-10 |
| Binary | `/home/andpod/.local/bin/agy`, an ELF 64-bit Go-compiled single executable |
| Platform | Linux x64 (Arch, kernel 7.2.3) |
| Backend | Herdr, in an isolated non-`default` lab session (`fm-lab-firstmate-agy-ad-*` via `bin/fm-herdr-lab.sh`); the live `default` session was unchanged throughout |
| Re-verified | 2026-10-29, `agy 1.4.10` on macOS (Darwin 25.6.0, arm64) through tmux 3.6a; see [Backend readiness](#backend-readiness-the-spawn-refuses-unproven-backends) |

Every command below ran inside the disposable firstmate task worktree, the named Herdr lab session, or an isolated tmux socket.
No captain fleet state was touched.

## Detection: ancestry only, no marker

```
$ agy --version
1.2.0
```

A live TUI's `/proc/<pid>/environ` carries no `AGY_*` or `ANTIGRAVITY_*` variable.
It does carry `AGENT=1` and `CLAUDECODE=1`, both inherited from the launching environment, so neither is an agy identity and neither is promoted to a marker.
Herdr's `pane process-info` for the same pane reports the foreground process as `name=agy` with `argv=["agy", ...]`, and `ps -o comm=` reports `agy`.
`bin/fm-harness.sh` therefore matches the anchored process name `agy` alone, and the spawn clears `CLAUDECODE`, `PI_CODING_AGENT`, `GROK_AGENT`, and `FM_PI_HARNESS` at the launch boundary.
`tests/fm-agy-harness.test.sh` pins the anchored match, the rejection of unrelated names containing the fragment, and that an inherited `CLAUDECODE` never outranks a real `agy` ancestor once the spawn clears it.

## Launch: positional prompt-interactive with auto-submit

```
$ agy --prompt-interactive "Reply with exactly AGY_LIVE_PROBE_OK and nothing else" --model gemini-3.8-flash-low --effort low --dangerously-skip-permissions
```

The brief submitted itself with no extra Enter, the turn ran, and the reply rendered in the pane.
A second launch into the same directory answered a fresh prompt the same way, so the shape is repeatable, not a first-run accident.
The footer rendered `Gemini 3.8 Flash · low`, proving both flags were accepted together.

## Trust dialog: pre-registered before launch, gated on brief processing

A first launch in a fresh worktree shows this dialog:

```
Accessing workspace:

/home/andpod/.treehouse/firstmate-7bab20/1/firstmate/agy-probe-tmp

Do you trust the contents of this project?

Antigravity CLI requires permission to read, edit, and execute files here.

> Yes, I trust this folder
  No, exit
```
`agy --help` (1.2.0) lists no trust flag or pre-registration command, but agy honours a `trustedWorkspaces` entry written to `~/.gemini/antigravity-cli/settings.json` ahead of launch.
Verified under a throwaway `HOME` holding a copy of `~/.gemini` (the real settings file was never written): a folder appended to that array by hand launched `--prompt-interactive` straight into its turn and rendered the reply with no dialog, while an unregistered sibling folder launched the same way parked on the dialog.
agy compares the pane's logical working directory, not its resolved path: a symlinked cwd whose real path alone was registered still parked on the dialog, so `bin/fm-agy-trust.sh` records both the logical path and its resolved form when they differ.
`bin/fm-spawn.sh` runs that helper before launch at the same point it pre-registers claude trust; the helper applies the same structural scope test (a linked worktree of the spawning project, never a primary checkout, a subdirectory, a plain directory, or the home directory), preserves every other key in the store, and writes atomically with a fingerprint check.
A failed registration is a stderr warning rather than a refusal, because agy's dialog preselects the safe answer and the gate below can answer it.
Two supervised Herdr runs in treehouse worktrees completed file-writing turns while the dialog was still unanswered at observation time (worker file and `done:` status line both verified on disk before Enter was ever sent to those panes).
Isolated runs in untrusted `/tmp` directories never reached the workspace until Enter: the turn spun through exploratory tool calls in agy's own scratch directory instead, and only the queued prompt ran after the answer.
One run left unanswered for several minutes wrote its file to agy's scratch directory instead of the workspace once finally answered.
The mechanism behind the difference was not established; path, backend, and latency were all varied across runs without isolating a single cause.
The spawn therefore does not depend on it: after pre-registration, `bin/fm-spawn.sh` runs a post-launch readiness gate (`agy_wait_for_working`) in the rovo/kimi launch-then-confirm shape as the backstop.
The [adapter reference](../../.agents/skills/harness-adapters/references/harness/agy.md#trust-and-where-the-decision-persists) owns the current readiness alternatives and trust ordering, including confirmation when the brief has already made progress between polls.
It also owns failed-launch retention and recovery rules.
`tests/fm-agy-harness.test.sh` covers the helper's registration and scope refusals against a throwaway store, and drives a fake pane whose dialog decision reads the store the spawn just wrote: the pre-trusted launch with no dialog, a dialog that renders anyway answered exactly once, the premature busy verdict on an unregistered path waiting for the dialog, both fail-and-close paths, and a kept record after a failure that closes exactly one window and that `bin/fm-teardown.sh` resolves.
Its Herdr readiness regressions cover completed tool turns, background tasks with a panel below the composer, and rejection of unstarted, unsubmitted, errored, untrusted, stale, dead, unreadable, and unruled frames.

## Model and effort

```
$ agy models
Fetching available models...
gemini-3.8-flash-high	Gemini 3.8 Flash (High)
gemini-3.8-flash-medium	Gemini 3.8 Flash (Medium)
gemini-3.8-flash-low	Gemini 3.8 Flash (Low)
...
```

`agy --help` documents `--effort` as `low|medium|high` and `--model` as the model for the session.
The bare `gemini-3.8-flash` id from this home's previous config is not listed; only the suffixed `-high`, `-medium`, and `-low` variants are.
`bin/fm-spawn.sh`'s `agy_model_validate` refuses a requested id a reachable `agy models` listing omits, and launches unvalidated with a stderr notice when the listing is unreachable.
The listing is a remote fetch (`Fetching available models...`), so the probe runs with stdin detached under the shared hard bound from `bin/fm-timeout-lib.sh` (15 seconds by default, `FM_AGY_MODELS_TIMEOUT`; a non-positive or non-numeric value clamps back to that default, because a non-positive bound is not a bound); a stalled fetch or a sign-in prompt is cut off and falls through to the unvalidated launch instead of blocking the spawn before any pane exists.
On `agy 1.4.10` (2026-10-29, macOS) the `--effort` help line reads `(low|medium|high|xhigh|max)`, and agy prints its whole help on stderr.
`bin/fm-spawn.sh` reads that line under the shared hard bound with stdin detached, but only when `xhigh` or `max` is requested.
It passes `xhigh` and `max` only when the line lists them, and otherwise keeps record-and-omit, which is the `agy 1.2.0` behavior.
`tests/fm-agy-harness.test.sh` pins both cases with a fake agy that prints its help on stderr.
A signed-out agy answers `agy models` with an empty catalog and exit 0.
agy's own log for such a run reads "Auth mode is unspecified, skipping fetchAvailableModels and returning empty response" and "You are not logged into Antigravity".
The stdout shape is inferred from that log; it was not captured directly, because a signed-out run on macOS needs a throwaway `HOME`, which raises the keychain dialog below.
`agy_model_validate` therefore runs the listing even when no model is requested, refuses an empty listing with exit 0 and names the sign-in step, while a failed or hung listing still launches unvalidated with a notice.
Print mode (`agy -p "Reply with exactly: AGY_PRINT_PROBE_OK" --model gemini-3.8-flash-low`) returned the exact reply with exit 0 in about 8 seconds, proving the credential path without a pane.

## Busy state: the pinned status row, unknown on absence

Mid-turn the pane rendered the status row and a spinner line at once:

```
⣯  Generating...
└ Tip: When reviewing a file edit, press f to see the full diff.
...
esc to cancel                                                           Gemini 3.8 Flash · low
```

The completed turn showed the reply, then the idle composer:

```
>
──────────────────────────────────────────────────────────────────────────────
? for shortcuts                                                         Gemini 3.8 Flash · low
```

`fm_busy_agy_tail_busy` and the delivery guard in `bin/fm-composer-lib.sh` match the `esc to cancel` token alone: the TUI pins that status row to the bottom of the pane for the whole turn, and the idle row replaces it with `? for shortcuts`.
The `Generating...` spinner word is deliberately not a signal: it is a free-floating output line, so ordinary worker output such as `Generating report...` would otherwise classify an idle worker as busy or acknowledge a submit that did not land.
No busy phase without the status row was observed live; every captured mid-turn frame carried it.
`fm_busy_classify` reports `unknown agy-regex` when the token is absent, because a long turn can scroll the marker out of the captured tail.
The signature is hardcoded with no environment override, so a stray variable can never change worker-state classification.
Herdr's own registry agreed throughout: `agent get` reported `agent_status=working` mid-turn and `idle` after, so on Herdr the native verdict carries busy with no new code.

## Interrupt and exit

A single `Escape` sent mid-turn through `herdr pane send-keys` cancelled it and printed this row, with the composer back at idle and no repolluted text:

```
  ⎿  Interrupted · What should Antigravity CLI do instead?
```

Sending `/quit` plus Enter exited the process; the pane closed under the `exec` launch, and Herdr reported the pane gone.
`bin/fm-control-lib.sh` records `Escape` once, no clear key, no ack source, and `/quit` for agy.

## Backend liveness: Herdr recognizes agy, tmux names it

```
$ herdr agent get w2:p1 --session fm-lab-firstmate-agy-ad-1599574-8823
{"result":{"agent":{"agent":"agy","agent_status":"idle",...,"agent_session":{"agent":"agy","kind":"id","source":"herdr:antigravity_cli",...}}}}
```

Herdr tracks agy natively (`antigravity-cli` integration, detected as `agent=agy`), so `fm_backend_herdr_pane_agent_state` returns `live` for every registered agy status and no exit-detection hardening was needed.
The tmux adapter classifies the anchored process name `agy` as `agent` through the shared name vocabulary in `bin/fm-agent-process-lib.sh`, the muse/omp precedent for short bare-word names.
agy is included in the session-lock name vocabulary in `bin/fm-session-lock-lib.sh` (`FM_HARNESS_RE` and `FM_HARNESS_NAMES`), recognizing an agy ancestor process as a verified session-lock holder.

## Composer: empty only under an identified agy owner

Byte-level capture of the idle pane shows a bare unstyled `>` between two full-width `─` rules, with an unstyled `? for shortcuts` cell and a dim (`SGR 2`) model cell in the status row below.
Until 2026-10-29 the shared classifier read that bare `>` as `unknown` under the dead-shell rule, so `bin/fm-control.sh <id> exit` never typed `/quit` and agy outlived its task.
The scanner sees this layout as the separated rule pair that pi and polytoken use, so the shape alone cannot name the owner.
`bin/fm-composer-lib.sh` now reads it as agy only when the owner is identified: the tmux probe in `bin/fm-tmux-lib.sh` maps a foreground `agy` process, and Herdr reports `agent=agy` natively.
The [adapter reference](../../.agents/skills/harness-adapters/references/harness/agy.md#operating-facts) owns the composer contract and its mode-placeholder exception.
The 2026-10-29 live panes on `agy 1.4.10` read `empty` when idle, and `exit` then stopped agy.
`tests/fm-agy-harness.test.sh` pins the empty, pending, and unknown cases for both owners and the tmux identity probe.
Live Herdr captures on 2026-12-02 from `agy 1.5.22` under the Solarized theme showed the `>` glyph in Solarized Blue `38;2;38;139;210` and an `Auto mode: edits & safe commands auto-approved` placeholder in base01 `38;2;101;123;131`, both below the ghost luminance ceiling, with an optional `press esc again to rewind` row between the closing rule and the idle footer.
`tests/fm-composer-lib.test.sh` and `tests/fm-agy-harness.test.sh` pin sanitized fixtures from those captures in both styled and unstyled forms, including refusal cases with muted draft text around the placeholder and on continuation rows.
Steering still confirms delivery: the Herdr submit core leads with the native `idle`-to-`working` transition, which agy performs, and the delivery footer regex covers the tmux path.
agy renders the busy footer late for that confirm loop - about 1.5 s after Enter for a short steer and 4-5 s for a realistic longer brief, measured live on `agy 1.2.1` (2026-09-12) against the shared budget's 3 x 0.4 s - so `bin/fm-send.sh` gives agy typed targets a longer default submit-confirm budget (20 retries, about 8 s at the default cadence); an explicit `FM_SEND_RETRIES` still wins and every other harness keeps the shared 3-retry default.
`tests/fm-send-agy-confirm.test.sh` pins the raised default and `tests/fm-agy-harness.test.sh` pins the Herdr transition path.
The delivery confirm keeps this transition path; the `empty` verdict serves exit and relaunch.

## Supervised task: spawn, steer, relaunch, and exit through the new path

A trivial scout ran end to end through `bin/fm-spawn.sh --harness agy` against the same isolated lab session: `spawned agy-e2e1 harness=agy kind=scout` with a treehouse-provisioned worktree, `--model gemini-3.8-flash-low`, and `--effort low` all recorded in task metadata.
The worker wrote its worktree file and appended `done: agy e2e turn complete` to its status file, which lives outside the worktree, proving prompt processing, tool execution, outside-workspace file access, and a new completion event.
Durable steering held: a `bin/fm-send.sh` message landed in the task inbox, the worker appended the steered lines to both files, and its inbox record moved to `handled/`.
Same-copy relaunch held: `bin/fm-control.sh relaunch --note` replaced the worker in place on the identical worktree, model, and effort, the replacement verified both prior lines intact and appended `relaunched: done`.
Exit held: `bin/fm-control.sh exit` stopped the worker, the registry returned `agent_not_found`, and the pane remained a lone shell in the worktree with all work intact.
No automatic quota failover was exercised or claimed; every handoff above was an explicit supervised relaunch.

## Primary and secondmate integration

Primary and persistent secondmate execution is verified through native `.agents/hooks.json` integration.
Session-open digest injection is implemented by `bin/fm-sessionstart-agy.sh` on the `SessionStart` event.
PreToolUse seatbelts enforce execution safety through `bin/fm-arm-pretool-check.sh --agy`, `bin/fm-cd-pretool-check.sh --agy`, and `bin/fm-subagent-pretool-check.sh --agy`.
[The token-free primary tests](../../tests/fm-agy-primary.test.sh) check each PreToolUse timeout in [the hook registration](../../.agents/hooks.json) and trace helper launches for an ordinary `git status` call.
In primary and secondmate homes, watcher commands are classified by the shared arm-command policy, `cd` commands are denied in favor of absolute paths or `cwd`, and subagent invocations (`invoke_subagent`, `define_subagent`) are denied while inspection tools (`manage_subagents`, `manage_task`) remain permitted.
Supervision continuity uses synchronous Stop-hook parking via `bin/fm-turnend-guard-agy.sh`, running `bin/fm-watch-arm.sh` (or the supervision host) which waits under the 28800s hook timeout until woken by an incoming event (bounded only when the optional `FM_AGY_PARK_TIMEOUT` is set) and falls back to bounded repair nagging via `bin/fm-turnend-guard.sh --agy`.
Session lock verification recognizes `agy` process ancestry via `bin/fm-session-lock-lib.sh`.

## Backend readiness: the spawn refuses unproven backends

The readiness gate uses the backend's current visible viewport; its accepted signals are owned by the [adapter reference](../../.agents/skills/harness-adapters/references/harness/agy.md#trust-and-where-the-decision-persists).
`bin/fm-spawn.sh` continues to limit agy launches to tmux and Herdr.
When the backend comes only from `config/backend` or runtime detection, as with the default orca, the spawn runs that one agy task on Herdr if its tools and version check pass, else on tmux, and prints a notice that names both backends.
The task record names the backend the task really runs on, so later control commands reach it.
An explicit `--backend` or `FM_BACKEND`, a relaunch onto another backend, or a host with neither Herdr nor tmux is refused before any worktree, endpoint, task record, or model fetch exists:

```
error: agy launch readiness is live-verified on the tmux and herdr backends only; backend=orca cannot prove the brief started. Select backend tmux or herdr.
```

`tests/fm-agy-harness.test.sh` pins that refusal for orca, zellij, cmux, and paseo, with no launch, no terminal call, no model fetch, and no task record.
It also pins the refusal of `FM_BACKEND=orca`, the fallback from a configured orca to tmux even when that Orca is not running, the preference for a working Herdr, and the refusal when neither is available.

| Backend | agy | Platform | Date | Result |
|---|---|---|---|---|
| Herdr | 1.2.0 | Linux x64 | 2026-09-10 | Verified; the sections above. |
| Herdr | 1.4.10 | macOS arm64 | - | Unverified; Herdr stays allowed on the 2026-09-10 Linux evidence above. |
| tmux | 1.4.10 | macOS arm64 | 2026-10-29 | Verified through the real spawn path; below. |
| Orca | 1.4.10 | macOS arm64 | 2026-10-29 | Refused. A real agy launch timed out in the readiness gate while agy was already running tool calls, because `orca terminal read` returns the output stream tail, which did not carry the pinned busy row. The visible-screen read is restricted to recorded Droid tasks. An orca set only in `config/backend` now falls back to Herdr or tmux for agy. |
| zellij, cmux, paseo | - | - | - | Refused; never exercised with agy. |

The first recorded tmux run used an earlier version of `tests/fm-agy-spawn-live-e2e.test.sh` on an isolated tmux socket, a throwaway treehouse pool, and a throwaway `HOME` holding a copy of `~/.gemini`, with `--backend tmux`.
It predates the durable custody and fresh relaunch-token checks now in that guard; its recovery success line does not prove those checks passed.
Recorded output:

```
$ FM_AGY_SPAWN_LIVE=1 bin/fm-test-run.sh tests/fm-agy-spawn-live-e2e.test.sh
spawned agy-live harness=agy kind=scout window=firstmate:fm-agy-live worktree=.../pool/.treehouse/scratch-c1c0cc/1/scratch
ok - agy 1.4.10 on tmux pre-registered trust and processed its brief in the worktree
ok - a failed agy readiness gate closed its own window and kept its record
ok - fm-control relaunched the kept agy record and the worker processed its brief
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=76837
```

The first case found the worktree in the throwaway trust store, and the worker wrote the brief's sum and its worktree path to its report.
The second case forced a readiness failure with `FM_AGY_READY_POLLS=1 FM_AGY_POLL_INTERVAL=0`: the spawn exited non-zero, its window was gone, and its record stayed.
The old recovery assertion could accept the first worker's report, so it does not establish that the replacement processed the brief.
The current guard probes a second allocation to reject reuse of the kept slot, then requires a fresh token supplied only in the relaunch note, the correct sum, and the original worktree on one exact report line.
That first run retired each task with `bin/fm-teardown.sh`, because the composer still read `unknown` and `exit` refused to type `/quit`.
The throwaway `HOME` also made macOS show "A keychain cannot be found to store 'antigravity'" (see [Keychain](#keychain-the-real-home-on-macos)).
A same-day live run with `FM_AGY_LIVE_MODEL=gemini-4-argon-high` set `config/backend=orca` with no `--backend` and shadowed `herdr` so the operator's Herdr session was never touched.
It proved the fallback notice to tmux, processed the brief, stopped each idle worker with `bin/fm-control.sh <id> exit` once the composer read `empty`, and checked that no `agy` process stayed in the worktree.
On macOS it kept the real `HOME`, and on exit it removed only its own `trustedWorkspaces` entries; the store matched its pre-run snapshot afterwards.
The custody and fresh-token checks above also passed live on 2026-10-29 with that model: a second allocation did not reuse the kept slot, the relaunch kept the original worktree, and the replacement wrote the fresh token, the sum, and that worktree on one report line.
The store kept the same JSON content; the cleanup rewrite writes `&` plainly where agy's own writer escapes it as `\u0026`.

The portable regression coverage for custody is in `tests/fm-agy-harness.test.sh` and `tests/fm-control-relaunch.test.sh`, using the self-contained Treehouse model in `tests/treehouse-helpers.sh` rather than a real Treehouse installation.
The cases cover slot reuse prevention, original-worktree relaunch, ownership refusal, post-publication send/signal/backlog failures, and capability refusal before endpoint creation or stopping the old worker.
The unpublished-allocation cases cover clean return and preservation of dirty or unreadable work, including tracked, staged, untracked, and failed-cwd-handoff cases; the [spawn header](../../bin/fm-spawn.sh) owns that cleanup contract.
The relaunch matrix also covers legacy Claude/Codex transitions without owner claims and with the project lock held.
The live-guard fixture rejects stale reports and incorrect tokens, sums, or worktrees, and checks that EXIT cleanup stops the isolated tmux server on success and failure, including report-wait failure.

## Keychain: the real HOME on macOS

agy keeps its sign-in in the macOS login keychain, and macOS finds that keychain through `HOME`.
Under a `HOME` with neither `Library/Keychains/login.keychain-db` nor the legacy `login.keychain`, agy runs signed out, and saving a sign-in makes macOS show "A keychain cannot be found to store 'antigravity'".
The keychain itself was healthy; only the substituted `HOME` hid it.
`bin/fm-spawn.sh` refuses an agy launch on macOS under such a `HOME` before anything launches, and names the cause.
`tests/fm-agy-harness.test.sh` pins the refusal with a fake `uname` that reports Darwin, and accepts a HOME that has only the legacy `login.keychain`.
Never press "Reset To Defaults" on that dialog; it does not apply to this cause.

## What is still unproven

The signed-out `agy models` stdout was inferred from agy's log, not captured (see [Model and effort](#model-and-effort)).
No in-pane auth prompt was observed; any auth prompt is a fail-loud credential blocker, not a handled dialog.
Orca support needs a visible-screen read for agy, like the one recorded Droid tasks use; until then agy on orca falls back as described above.
No slash-skill invocation form was verified, so skill invocation stays natural language.
`--continue` and `--conversation` resume were never exercised; recovery uses deterministic relaunch from the brief on disk.

## Refreshing this record

Run the portable suite and the live guard after any agy upgrade, because the process name, marker set, trust dialog text, rendered busy/interrupt text, brief-progress rows, and composer/task-panel layout are vendor-controlled surfaces used by the adapter:

```
bin/fm-test-run.sh tests/fm-agy-harness.test.sh
bin/fm-test-run.sh tests/fm-control-relaunch.test.sh
FM_AGY_SIGNALS_LIVE=1 bin/fm-test-run.sh tests/fm-agy-signals-live-e2e.test.sh
FM_AGY_SPAWN_LIVE=1 bin/fm-test-run.sh tests/fm-agy-spawn-live-e2e.test.sh
```
