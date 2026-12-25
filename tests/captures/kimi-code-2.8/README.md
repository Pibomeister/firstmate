# Kimi Code CLI 2.8 composer and delivery captures

These files are visible panes of real Kimi Code CLI 2.8 sessions in a 54-column pane, the width at which the context cell wraps onto its own footer row below the status row.
The `test_matrix_kimi_280_*` cases in `../../fm-composer-lib.test.sh` classify them, and the `test_kimi_280_*` cases in `../../fm-kimi-harness.test.sh` replay them through the fake pane as the screen after the brief pointer is submitted.

## Capture provenance

The home directory in every path is redacted to `/Users/operator-home/`, a name of the same width, so the box geometry is unchanged.

| File | Source | What the pane shows |
| --- | --- | --- |
| `herdr-ready.pane` | Kimi Code CLI 2.8.0 on Herdr, `pane read --source visible`, 54 columns, recorded 2026-12-02 | The ready pane before submission: the `✦` model notice, an empty `│ > │` box, and the status row over `context: 0% (0/1M)` |
| `tmux-submitted.pane` | Kimi Code CLI 2.8.1 in tmux 3.6a, `capture-pane -p`, 54x24, recorded 2026-12-02 | One second after Enter: the submitted pointer echoed as `❯ Read the brief at` with its wrapped path, the spinner, an empty box, and `context: 0% (0/1M)` |
| `tmux-turn-done.pane` | The same 2.8.1 session after its turn finished, with the earlier transcript rows above the turn dropped | An empty box over the status row and `context: 4% (35k/1M)` |
| `tmux-pointer-typed.pane` | Kimi Code CLI 2.8.1 in tmux 3.6a, 54x24, with the pointer typed and not submitted | The pointer wrapped over four content rows of the box, with the tmux cursor on the last of them (row 20) |

The 2.8.1 sessions ran `kimi --auto` from a scratch directory with the installed configuration, and the submitted brief asked only for the reply `OK`.
Kimi 2.8.1 drew the echoed message with `❯` (U+276F); the `✦` (U+2726) on these panes opens the model notice, not an echoed message.
Until the turn finished, the context cell stayed at `0%`.

## Replay limits

The replays prove how `bin/fm-composer-lib.sh` and `bin/fm-spawn.sh` read these exact panes.
They do not prove that a later Kimi release still renders them.
