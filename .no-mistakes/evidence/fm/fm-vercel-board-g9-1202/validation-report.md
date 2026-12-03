# Board integration test evidence

The test phase passed at `8365f1643c4229291901678c1a51966c4c3344d7`. The direct commands and durable watches worked against disposable local Board 0.57.1 instances. No decision is required in this report. The outer executor owns later pipeline steps.

## Scope and oracle

The real `fm-board.sh`, `fm-procevent-board.sh`, and generic process-event runner drove `@vercel/board@0.57.1` with its real CLI and SQLite backend. Direct command checks also used the installed Vercel CLI 67.0.0. The independent oracle was the published Board read/wait event contract at upstream commit `988ff29b92e206232a9b65d24bfd19248c44a74b`, actual Board readbacks, and the operator contracts in the changed documentation. All Board records were synthetic. The deployed fork and ZFlow instance were not accessed. These results prove local adapter behavior, not deployed-fork or tenant behavior.

## Targeted baseline

Both commands completed with exit 0:

- `TMPDIR="$PWD/.validation/tmp" bin/fm-test-queue.sh run -- bash tests/fm-board.test.sh` ([log](fm-board-tests.log))
- `TMPDIR="$PWD/.validation/tmp" bin/fm-test-queue.sh run -- bash tests/fm-procevent-board.test.sh` ([log](fm-procevent-board-tests.log))

The machine queue offloaded the direct-adapter suite to its configured worker and ran the watch suite locally. Neither was a full repository run. No lint, formatter, push, PR, or CI phase ran here.

## Live demo

| Scenario | Result | Evidence |
| --- | --- | --- |
| Local Board setup and literal channel prefixes through vb and installed vercel | Pass | live-board-transcript.log |
| Local Board safe attributed post/reply, idempotent retry, dry run, and ambiguous-target refusal | Pass | followup-transcript.log |
| Local channel watch checkpoints idle time, captures gap arrival and edited old message once, and emits acknowledgable wakes | Pass | live-board-transcript.log |
| Local thread watch checkpoints before polling and captures a reply posted before its first listener | Pass | live-board-transcript.log |
| Local mention watches preserve person and person/agent handles and explicit profile filters | Pass | live-board-transcript.log |
| Local watch history stays isolated across target/filter/profile/endpoint changes and retired-name reuse | Pass | live-board-transcript.log; scope2-transcript.log |
| Local config failures, Board outage, and injected HTTP 429 produce durable terminal diagnostics | Pass | live-board-transcript.log; rate-transcript.log |

The [main CLI transcript](live-board-transcript.log) includes preflight, channel listing, durable registrations, captured events, wake publication, summaries, acknowledgements, and terminal retirement. Message `11` was edited at cursor `13`; a later poll timed out without replaying it. Both person and person/agent mention watches first ignored an unrelated post and then captured the matching post.

The [corrected write demo](followup-transcript.log) demonstrates byte-preserved shell-looking text, idempotency, explicit agent/user identity, replies, dry runs, and refusal of ambiguous channel targets through both CLI styles. No payload command ran.

The [scope probe](scope2-transcript.log) deliberately saved high cursor `6`, then recovered older events in a different channel, thread, mention filter, and profile. A retired name also recovered channel B's older message `2`. This rejects the original cross-scope high-water failure.

The [HTTP fault probe](rate-transcript.log) ran the real CLI through a localhost proxy that injected HTTP 429. The runner captured one `rate-limited` result, retired the registration, and listed no remaining source.

## Corrected driver assumptions

Initial attempts are retained. The first write driver assumed newest-first channel order; the actual response contained the correct user-authored message later in the array. The replacement checks the returned ID and passed. The first stronger scope probe expected a reply when `--after 0` explicitly includes the root event; the replacement uses the root as the expected earliest event and passed. These were driver-oracle errors; no product or repository tests changed.

## Cleanup and limits

All owned Board processes exited with status 0; no process-group members remain. The fault proxy stopped and its thread joined. The disposable package installation, synthetic credentials, lab homes, claims, SQLite databases, and temporary files were removed from the worktree. Evidence remains here. The source revision and tracked files were unchanged. This is a CLI change; transcripts and persisted result documents provide the end-user evidence, with no UI screenshot required.
