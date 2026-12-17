# Muse live validation evidence

Run date: 2026-12-16
Product: Muse Code 1.5.0 (1.5.0-R11039.1), Herdr 0.7.4
Isolation: generated `fm-lab-*` Herdr sessions, echo provider, disposable XDG config/data roots. Every lab was torn down.

## Commands

- `muse-live-validation.sh` drove `bin/backends/herdr.sh` against a real Muse pane. Its complete result is in `muse-live-transcript.log`.
- `muse-hint-live.sh` drove the same composer guard against a real catalogue hint. Its result is in `muse-hint-transcript.log`.

## Observed product behavior

### Real catalogue placeholder and operator draft

`muse-hint-live/hint-pane.txt` is the actual pane after an echo-provider turn. Muse drew `Type @ to search and insert workspace file paths` with no operator input. `fm_backend_herdr_composer_state` returned `empty` and composer extraction returned zero bytes. After typing `FM_HINT_DRAFT_9527`, `muse-hint-live/hint-typed-pane.txt` shows the draft and the same guard returned `pending` with the exact typed content.

### Ordinary submit

The adapter returned `empty` for `FM_MUSE_ROUNDTRIP_9527`. The real Muse pane and isolated session log contained the submitted token, and the pane rendered Muse's echo response. See `muse-live-r2/normal-submit-pane.txt`.

### Actual admission refusal and recovery

Making only the disposable Muse session log unwritable reproduced the product refusal. `muse-live-r2/refusal-frozen-pane.txt` shows `Message not sent`, `turn admission intake is not durable`, `ack withheld`, and the retained `echo after freeze` draft.

Direct recovery returned 0, sent one Ctrl+U and no Enter, and left the composer empty. The command trace is `muse-live-r2/direct-recovery-commands.log`.

A second refused submit through the full adapter returned `send-failed`, sent exactly one Enter and one Ctrl+U, and left the composer empty. See `muse-live-r2/adapter-refusal-commands.log` and `muse-live-r2/adapter-refusal-recovered-pane.txt`.

### Foreign-draft protection

With the warning still visible, recovery was asked to clear a different outgoing message while the composer held `FM_FOREIGN_OPERATOR_DRAFT_9527`. It returned the unproven-draft status and sent no text or keys. `muse-live-r2/foreign-draft-preserved-pane.txt` shows the untouched draft; `muse-live-r2/foreign-draft-commands.log` contains only the capture read.

### Exit with stale warning

After the refusal warning remained in scrollback, `/exit` returned `unknown`, sent one Enter, and returned to the launching shell. `muse-live-r2/exit-shell-pane.txt` shows the old warning above Muse's resume instruction and shell prompt; `muse-live-r2/exit-commands.log` is the command trace.
