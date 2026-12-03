# Kimi Code

Verified on 2026-09-17 with Kimi Code CLI 2.0.0.
The folder prompt was recorded again on 2026-10-23 with Kimi Code CLI 2.3.0 and 2.3.1, which reworded it; `tests/fm-kimi-trust-prompt-live-e2e.test.sh` refreshes that evidence against the installed binary.
[Runtime backend verification](../../../../../docs/verification/runtime-backends.md#2026-10-29-kimi-code-cli-240-trust-dialog-and-installer-python-through-tmux) owns the Kimi Code CLI 2.4.0 tmux trust-dialog and installer evidence.

## Operating facts

| Fact | Value |
|---|---|
| Binary | Absolute executable resolved from `PATH`, then executable `$HOME/.kimi-code/bin/kimi`; spawning refuses if neither exists. |
| Launch | Bare interactive TUI with `--auto`, followed by readiness-gated pointer delivery; positional prompts are rejected. |
| Models | Observed default `kimi-code/kimi-for-coding`, `kimi-code/kimi-for-coding-highspeed`, `kimi-code/k3`, and `kimi-code/k3-256k`; use `kimi provider list --json` for current configuration. |
| Busy state | Standalone Kimi is unknown pending a live-verified semantic source, preferring Wire's `prompt` lifetime then documented hooks including `Interrupt`; Kimi behind Pi uses Pi lifecycle, and the moon-phase spinner is never a state source. |
| Exit command | `/exit`. |
| Interrupt | Single Escape, which prints `Interrupted by user`. |
| Skill invocation | `/<skill>`, for example `/no-mistakes`; Firstmate skills are discovered. |
| Autonomy | `--auto` is the `Never Ask` tier; `-y` and `--yolo` now select the distinct, weaker `Ask When Needed` tier and are not used. |
| Trust dialog | A fresh worktree shows `Trust this folder?` with the affirmative option pre-selected; spawn reads the visible pane, recognizes the complete dialog (its title, both navigation-hint tokens `↑↓ navigate` and `Enter select` - matched separately so a hint wrapped in a narrow pane still counts - and one recorded option pair: `❯ Trust this folder` with `Don't trust` on 2.0.0, `❯ Trust and continue` with `Exit` on 2.3.0), sends Enter on every poll the complete dialog is still there, verifies that a later visible-pane capture no longer contains it, and then continues the ordinary readiness gate. A 2.3.0 prompt that announces project MCP servers (`Start N MCP server(s) automatically` over `Config: <file>`) is never answered, because Enter starts those servers before any login and Kimi's per-folder trust is not a consent decision that covers them; the launch fails naming that reason, and the operator removes the servers from the file the `Config:` line names. A prompt that pages its disclosure (`←→ page · N / M`) receives no key either, because the announcement can sit on a page that is not shown, and a prompt collapsed for a short terminal is never the complete dialog. `bin/fm-kimi-trust-lib.sh` owns the predicates and `tests/captures/kimi-code-2.3.0/README.md` the recorded wordings. Trust is never pre-registered in `config.toml`; the dialog is answered live. |
| Slash submission | One Enter submits, with no popup swallow or settle hazard. |
| Environment marker | None; identity comes from process ancestry command name `kimi`, which `../../../bin/fm-harness.sh` keeps a retained foreign marker from overriding. |
| Composer | Bordered box with a bare `>` prompt glyph and no observed ghost or placeholder text; `FM_COMPOSER_KIMI_CONTEXT_RE_DEFAULT` in `bin/fm-composer-lib.sh` owns recognition of the footer below it. |
| Effort | `kimi provider list --json` exposes per-model `supportEfforts` values `low`, `high`, and `max` plus a `defaultEffort`; the launch flag and mapping remain unverified, so spawn records and omits requested effort per `references/common/model-and-effort.md`. |

## Readiness-gated start

`../../../bin/fm-spawn.sh` launches Kimi bare, handles the complete trust dialog when it appears in a wording `bin/fm-kimi-trust-lib.sh` recognizes, waits for the composer box or `Welcome to Kimi Code!`, sends only `Read the brief at <absolute-path> and follow it exactly.`, and requires a cleared composer plus either the echoed submission or nonzero context before accepting delivery.
Kimi 2.8 echoes the submission as `❯ Read the brief at` and keeps the context cell at `0%` until the turn ends, so the echo is the only signal inside the delivery window; `kimi_pane_echoes_pointer` in [fm-spawn.sh](../../../../../bin/fm-spawn.sh) owns the accepted glyphs and the rule that the echo counts only above Kimi's own context cell.
[Runtime backend verification](../../../../../docs/verification/runtime-backends.md#2026-12-02-kimi-code-cli-28-echoed-pointer-and-wrapped-footer) owns the 2.8 evidence.
Kimi 2.3.0 reads a root `.mcp.json` at the git worktree root as a project MCP declaration in addition to `.kimi-code/mcp.json`, while its documentation names only the latter; the prompt names whichever file declared the servers on its `Config:` line, which is why the refusal reads the prompt rather than any file.
Every trust predicate reads `fm_backend_visible_capture` - the viewport with no scrollback - never the 120-line history read the delivery gate uses: the dialog is a TUI frame, and a history-backed capture would keep reporting it after Kimi redrew past it, storming Enter into a live composer and then failing an already trusted spawn.
`FM_BACKEND_VISIBLE_CAPTURE` in `bin/fm-backend.sh` is the authoritative capability list; [`docs/rex-backend.md`](../../../../../docs/rex-backend.md#current-operation-and-safety) explains Rex's derived viewport.
Orca now exposes a viewport, but Kimi readiness and typed submission have not been live-verified there; cmux lacks a verified viewport.
Spawn refuses Kimi on Orca and cmux before creating a worktree or pane.
A failed viewport read ends readiness with the backend named, and a blank successful read restarts the two-capture ready count without claiming a cleared dialog.
Kimi's trust answer can be retried only while the complete dialog remains on the live viewport, since the CLI can swallow an Enter during startup.
Trust is accepted only after a later viewport capture proves that the dialog cleared; a stuck dialog reports the observed signals and answer count.
Before cleanup can close the pane, a readiness refusal attempts to save evidence at the path named in its failure detail; if that write fails, the detail reports the failure.
`kimi_ready_refusal` in [fm-spawn.sh](../../../../../bin/fm-spawn.sh) owns that record's format.
Start a readiness diagnosis from the saved capture, when available, and compare it against the predicate in the Firstmate code root that actually ran the spawn; a secondmate home may run a different revision.
Any single marker of the dialog on that visible pane - `Trust this folder`, `Trust and continue`, or the negative `Don't trust` option - withholds the ready verdict, because a capture caught mid-redraw and a capture that has painted only the box title both miss the complete dialog while the banner above it would otherwise read as ready. The banner also prints before the dialog paints at all, which no single capture can distinguish from a ready pane, so the verdict additionally requires two consecutive captures that are each ready and free of dialog text; a capture that is not ready, and a blank one, restarts that count, which is what keeps the pre-banner boot captures and redraw frames from spending it.
`spawn_gate_endpoint_cleanup` in [fm-spawn.sh](../../../../../bin/fm-spawn.sh) owns failed-gate endpoint cleanup and provisional-record retention.
This launch-then-send shape is mandatory because Kimi rejects positional instructions as an unknown command.
The path must be absolute because the instructions live outside the task worktree and Kimi reads them there without `--add-dir`.

Sending before readiness was reproduced as a silent drop with zero exit status, an empty composer, `context: 0%`, no echoed user message, and a healthy-looking idle pane.
The startup input-readiness window is the established cause; the banner is not.
An early Enter can expand the composer to multiple content rows, leaving pointer text on the first row and the cursor on an empty later row.
The shared tmux reader therefore locates the complete bordered composer and treats real text on any content row as positive evidence that submission remains pending.
No rendering signal proves Kimi will accept input during this window, so delivery retries Enter through the shared submit core and retains the postcondition verification rather than relaxing readiness.

Observed spinner captures had optional leading whitespace, a moon-phase glyph, whitespace around `·`, and rotating tip text, including during tool execution.
The delivery-only matcher requires the observed whitespace, deliberately excludes the unobserved zero-whitespace form, and does not require trailing tip text.
Kimi's footer tip can show `ctrl+c: cancel` while idle, and its idle bar can contain lowercase `thinking` as an effort label.
Neither is a busy-state source.
The delivery-only spinner match covers the full moon-phase glyph set but remains locale- and emoji-font-sensitive because Kimi exposes no stable ASCII busy token.

## Crew turn-end hook and primary limit

Kimi is outside the primary turn-end guard scope.
[Configuration](../../../../../docs/configuration.md#installed-hooks-and-launch-details) owns the Kimi installer prerequisites and links to the interpreter search contract.
`../../../docs/turnend-guard.md` owns its separate global hook surface and captain-approved crew wake integration.

`../../../bin/fm-spawn.sh` installs one marker-delimited Firstmate entry in `$HOME/.kimi-code/config.toml`, one silent always-zero hook script, and one private token registry under `$HOME/.kimi-code/fm-turn-end.d/`.
Each Kimi worker worktree receives a gitignored `.fm-kimi-turnend` pointer.
The global hook touches `state/<id>.turn-ended` only when the Stop payload's `cwd`, pointer, and registry entry all agree.
A guarded silent hook cannot be verified from absence of effect, so prove invocation with an unguarded probe before concluding it did not fire.
The guarded turn-end signal remains a wake notification.
Standalone Kimi has no busy-state source until one is live-verified.
