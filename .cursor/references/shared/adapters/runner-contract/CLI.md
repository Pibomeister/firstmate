# `ak runner` on stock Firstmate

Firstmate owns one service per crewmate run. Start it with a supervisor-held admin token and a
task-specific worker token of at least 32 characters each:

```text
AK_RUNNER_WORKER_TOKEN=<task-token> \
  ak runner serve --socket <private-socket> --state-dir <private-state> \
    --worker-root <task-worktree> --run-id <run-id> \
    --admin-token-file ~/.config/agent-kit/runner/<run-id>/admin.token \
    --seat-config <private-seat-config> [--council-config <private-council-config>] \
    --verify-config <private-verification-config> \
    --effect-config <private-effect-config> \
    --event-config <private-event-config> --loop-config <private-loop-config> \
    --kit-root <installed-bundle-root>
```

The admin token file must be mode 0600 and sit outside the Firstmate home, the worker worktree and
every git checkout or git directory. `serve` refuses worker-root and git-checkout locations;
`.cursor/bin/ak firstmate seat-judge` also checks the Firstmate home. Never
write its path into a brief or another worker-visible file. On a same-user install a deliberately
adversarial worker can still read it: these rules guard against accidents and are not isolation.

The socket parent and configs must exist outside the worker worktree and shared Git common
directory. The service holds its own state and evidence there. The worker receives only the socket
and task token. Both callers use `.cursor/bin/ak runner call <verb> --json <request-file>`, with
`AK_RUNNER_SOCKET` and `AK_RUNNER_TOKEN` set for their respective token. A supervisor command file
must be supervisor-owned; a worker-authored file never supplies effect commands.
The installed `bin/ak` exposes `runner serve|call`; `--kit-root` pins the installed bundle whose
policy and procedure the service reads. The service refuses a bundle inside the worker root.

`start` requires the approved charter to allow `runner-grants`, `trusted-evidence` and
`independent-context`. `status.autonomy` reports `autonomous` only when the live service has both
private adapters and the charter allows `event-delivery` and sets `audit_cadence_seconds`; otherwise it reports `guided` and
names what is missing. A charter requesting unattended mode cannot use `decide` while guided.

| Verb | Caller | JSON argument shape |
|---|---|---|
| `start` | Firstmate | `{"run":"r","charter":"/private/charter.json","implementer":"actor-id","revision":"<full-git-sha>","standing_grant":{"charter_hash":"sha256:<digest>","covers":"autopilot.start","controller":"firstmate","run_id":"r"},"excluded_actors":["author-id"]}` |
| `status`, `ledger` | Worker | `{"run":"r"}` |
| `packet` | Worker or Firstmate | `{"run":"r","card_id":"align-1"}`; returns a frozen card, operation, approving option and evidence hashes without either seat's judgment |
| `collect` | Firstmate | `{"run":"r","id":"receipt-id","source":"/private/receipt","revision":"<full-git-sha>","kind":"source"}` |
| `revision`, `verify` | Firstmate | `{"run":"r","revision":"<full-git-sha>"}` or `{"run":"r","evidence":"verify-id"}`; records a changed head or an already collected verification receipt |
| `event`, `charge` | Firstmate | `{"run":"r","key":"event-key","payload":"..."}` or `{"run":"r","limit":"fix_cycles","amount":1,"subject":"finding-id"}`; the event is persisted before its private consumer wakes |
| `delegate`, `progress`, `finish` | Firstmate | `delegate`: `{"run":"r","id":"owner-1","amount":120,"parent":"optional-parent"}` where amount is expected seconds; `progress`: `{"run":"r","id":"owner-1","kind":"commit","source":"<observed-ref>"}`; `finish`: `{"run":"r","id":"owner-1"}` |
| `verdict` | Firstmate | `{"run":"r"}` after full review and readiness; records full-change stable patch-id and head before merge preparation |
| `question` | Worker | `{"run":"r","id":"question-1","source":"exact blocker text"}`; to answer, also supply `"rationale":"answer","kind":"code","evidence":"source.ts:42"`. See [prioritized questions](#prioritized-questions) for continuation and alarm rules. |
| `prepare` | Worker | `{"run":"r","card":{"id":"align-1","operation":"align.run","grant":{"charter_hash":"sha256:<digest>","covers":"align-answer"},"question":"...","options":["yes","retry"],"approve":"yes","evidence":["receipt-id"],"artifact_hash":"sha256:<digest>"}}`; `no` and `retry` cannot be the approving option, and the runner reserves a slot for its human `no` |
| `judge` | Firstmate | `{"run":"r","card_id":"align-1","seat":"seat-a","actor":"supervisor-a","dispatch":"fm-task-a","choice":"yes","rationale":"...","input_dispatches":[],"lineage":["supervisor-a"]}`; submit the other seat separately |
| `decide` | Worker | `{"run":"r","card_id":"align-1"}`; configured launchers may supply the two judgments before the decision. A card that is not the next permitted action is an error and leaves the run unchanged; decide it once its phase arrives. A launcher that fails or answers outside the options refuses the card with its error |
| `answer` | Firstmate | `{"run":"r","card_id":"align-1","choice":"no","actor":"captain","rationale":"..."}`; the runner always accepts `no` as a refusal even when the card omits it. The escalation recommends `no` by default and names the operation and approving option. After any non-approving human choice, including `retry`, every later card for that operation goes to a human until one approves. An approving answer at a charter cap stops at `cap-reached` |
| `cancel` | Firstmate | `{"run":"r","actor":"captain","rationale":"Stop this run."}`; records actor, rationale and time in the ledger, clears an open escalation and sets the durable `cancelled` stop even at a cap. A completed run cannot be cancelled. It does not undo a confirmed effect or reconcile a performed effect awaiting read-back |
| `sync`, `run-verify` | Worker | `{"run":"r"}`; sync observes the current Git revision and diff, while verification executes only the private configured command. Under a lifecycle verification config, `run-verify` takes `{"run":"r","check":"v-t1","receipt_id":"verif-v-t1"}` and records a lifecycle verifier receipt ([below](#lifecycle-verifier-receipts)) |
| `effect` | Firstmate | `{"run":"r","effect":"pr-open","target":"repo/pr-identity","input_hash":"sha256:<digest>"}` |
| `complete` | Firstmate | `{"run":"r"}` after a current ship decision, verification and remote read-back |

The private seat config names exactly two launchers, each with `seat`, `actor`, `lineage` and a
`command` argv array. `serve` requires distinct seats and actors and rejects cross-seat lineage
violations of [seat independence](CONTRACT.md#3-seat-independence) with
`seat configuration lineages must be independent`. `judge` rejects such a lineage with
`invalid or excluded seat`; `decide` rechecks persisted judgments and returns `needs-input` with a
`runner:seat-independence` escalation if the pair violates the rule.
Each launcher receives a frozen card on stdin and returns JSON with `choice` and
`rationale`. The optional private council config (ADR-0015) names the blind veto seat as
`{"veto":{"seat":"...","chain":[{"actor":"...","lineage":["..."],"command":["..."],"requested":"..."}]}}`.
The outbound cap, launcher timeout and deny-list are fixed and no configuration changes them. Only its owner may read or write
it. `serve` refuses a council config that names a `pair`, a chain that repeats an actor, or a veto
lineage shared with either seat launcher. A veto launcher may add `model_served` to its answer.
The card records the launcher's `requested` label, `unspecified` when absent, and the
answer's `model_served` as served, `unverified` when absent. The admin token reads that record through
`status`. A worker token sees only the veto's `status` and `choice`, and the escalation names no seat. A charter that requires the veto, served without
a council config, records an unavailable veto under seat id `veto` and refuses every approving pair
with `runner:council-veto`: there is no `judge`
equivalent for the veto seat. Seat launchers and effect commands run from the private state directory with worker-root
runtime configuration and `PATH` entries removed. The verification command alone runs from the worker
root, so it executes worker-controlled code under the runner's OS identity; isolate that identity
from supervisor secrets when workers may be adversarial. Under stock Firstmate those launchers must
dispatch separate ordinary crewmates, not children of the implementing worker. Alternatively
Firstmate submits `judge` after arranging both crewmates itself. The private verification config is
`{"command":["..."]}`, or `{"lifecycle":{...}}` for [lifecycle verifier receipts](#lifecycle-verifier-receipts). Use absolute script and file paths in the private seat and effect configs;
their working directory is the state directory, and a worker-root `node_modules/.bin` entry is not
available on the filtered `PATH`. The optional private
effect config is `{"adapters":[{"effect":"pr-open","read_back":["..."],"perform":["..."]}]}`;
`{target}` and `{input_hash}` in an argv element are replaced by the runner. A request cannot
carry either command array.

The private event config is `{"command":["..."],"timeout_ms":10000}`. The supervisor supplies
the timeout; the runner guesses no cap. Its command receives
`{"run":"r","key":"event-key","payload":"..."}` on stdin and returns a matching
`{"run":"r","key":"event-key"}` only after handing the wake to the controller. It receives a
run-scoped worker socket token, never the admin token. The private loop config has the same
command and timeout shape. Without `limits.outage_backoff_seconds`, a timed-out event consumer
leaves the event pending and the run guided. When that field is set, a timeout is a transient
event-delivery failure, named only after the window. A timed-out or failed loop command stays autonomous and retries on the charter cadence
while `limits.delegate_replacements` is unspent and a delegate remains active. Status goes guided
when that cap is spent and names `delegate-replacements`. A cap of N allows N failed attempts,
and the Nth one halts the audit, so a cap of 1 allows no retry. Without `limits.outage_backoff_seconds`,
a charter that omits the cap supplies no retry budget, so the first loop failure goes guided and
names `audit-failed` until a later tick succeeds. When the charter sets
`limits.outage_backoff_seconds` (minimum 300, maximum 86400), a transient loop-probe
or event-delivery failure retries with exponential delay starting at 5 seconds and doubling, capped
by the time left in that window. The window is a wall-clock bound, and elapsed is a high-water mark against the file clock and a
monotonic clock, so a clock step back cannot un-name a visible failure. Status names `audit-failed` or
`event-delivery-failed` once the failure has lasted at least that many seconds from the first
failure in the streak, even while `limits.delegate_replacements` is unspent and the audit is still
retrying. Cap exhaustion can still halt earlier. A later success clears the streak. The naming window
is in memory; a serve restart starts a new one. While `limits.outage_backoff_seconds` is set, the
last audit-adapter failure and a halted refused `auditTick` are persisted on the run, restored
before listen, and cleared only after a successful tick, so `decide` stays refused across restart.
A missing halt after a torn write or a deleted field is the same as main, which never persisted it; the run file is runner-owned state, and hand-deleting fields is tampering.
When that field is set, `decide` is refused with `event delivery retry in progress` while a delivery
is in flight or not healthy and `event-delivery-failed` is not yet named, until the next successful
ack. Once `audit-failed` is named, `decide` is the guided-mode refusal, not `audit retry in progress`
and not `event delivery retry in progress`. Auth failures, bundle drift, and a refused `auditTick`
still go guided on the first failure. A charter that omits the field keeps the first-failure
behavior above. On a charter cadence the loop receives a `probe` request listing every active delegate
and the recorded procedure identity; it must return the same `probed` list and a `progress` list
whose entries name delegate, side-effect kind and observed ref. For each delegate with no side
effect within its expected runtime, it receives `stand-down-replace` with a stable key and returns that key,
`stood_down:true`, a replacement id and its expected runtime after read-back. A failed probe
records no progress, and a failed replacement records no replacement for its delegate, which stays
active. Effects of earlier steps in the same tick stand. No failure approves a checkpoint. While a
failed attempt waits for its retry tick, `decide` is refused with `audit retry in progress` until the
next successful tick; the supervisor retries `decide` after one cadence. This is a transient wait, not a
guided handoff. Both config files must be outside the worker root and shared
Git directory. Restarting the service replays unacknowledged events and resumes the audit timer
for active delegates.

On stock Firstmate, `.cursor/bin/ak firstmate seat-launch` accepts the runner's `packet` JSON, a private
evidence directory, the captain's intent file and the implementer worktree. It registers a new
task, runs stock `fm-brief.sh --scout`, fills its brief with the frozen packet and hash-checked
evidence, and runs stock `fm-spawn.sh --scout`. After that crewmate writes its normal report,
`.cursor/bin/ak firstmate seat-judge` reads the final `{"choice":"...","rationale":"..."}` line, checks
Firstmate's scout task metadata and submits `judge` with the supervisor token from
`--admin-token-file`. Its request file stays beside that private token, outside the scout's task
directory. Use distinct task
ids and worktrees for the two seats. Firstmate owns their normal status and teardown lifecycle.

A refusal is an operation result or CLI error. A `needs-input` result contains one escalation with
six required fields plus the runner's operation and approving option; its options always include
the runner's `no`, even if the worker's card did not. The crewmate reports it
through its normal Firstmate status and inbox rather than
polling, and Firstmate relays the human's ruling with `answer`. A changed worktree makes old evidence stale. After normal delivery changes the head,
`sync`, `run-verify`, review and ship must run again before `complete` can succeed. Merge and deploy
are never granted by these commands.

The runner pins an absolute Git executable when the service starts. Each snapshot Git subprocess
has a ten-second limit, and a nonregular Git index or HEAD refuses the snapshot. Snapshotting reads
raw worktree bytes and recursively reads attached nested repositories, so large trees and nested
repositories add I/O cost. Git ignores remain relevant to untracked files: `.git/info/exclude` can
hide a top-level file, nested repository ignores can hide nested edits, and a gitlink whose `.git`
entry is absent is not traversed. Keep gate evidence and verification tied to the actual source
tree; the fingerprint alone does not establish that these hidden files were reviewed.

For worker-authored checkpoint evidence, the worker writes a file, calls `sync`, and reports its
path, proposed id and kind to Firstmate. The supervisor copies it into private runner intake and
calls `collect` with the admin token. Firstmate returns the accepted id and hash through the task
inbox. Only then does the worker name that evidence id on a prepared card. The file the worker
wrote is a proposal, never the runner's trusted gate record.

## Prioritized questions

Register a question before investigating prioritized work. Its id must use lowercase letters,
digits and hyphens, beginning with a letter or digit; `source` is nonempty exact blocker text.
Reuse both while investigating: changing the text is refused, and only one unresolved question
may be registered per run. Registration persists the question and starts its 600-second clock,
including time spent investigating. Calls without an answer return `investigate` before the
deadline and `blocked` at or after it.

Check the order, code and authorized evidence already in hand. Submit an answer directly with
all three answer fields: nonempty `rationale`, `kind` (`order`, `code` or `evidence`) and nonempty
`evidence` source reference. Partial or unsupported answers are refused. An accepted answer
returns `continue` with the answer and reference, clears the pending alarm and permits a new
question id. Reusing an answered id without answer fields returns its recorded answer.
Question handling preserves the run state and any approval stop; a worker's answer attests to a source and grants no
checkpoint authority.

The live service emits unresolved blocker text verbatim on stderr once when its deadline is
reached, even without another worker call. Status requests, audit ticks and retries of the same
unresolved question do not reprint it. Question deadline changes and run start, cancellation or
completion rearm or clear the alarm; cancellation and completion suppress it. Restart restores
the recorded deadline and prints immediately if it is overdue; emission is not recorded across
service restarts. Firstmate displays this output; its outer-supervisor duties are in
[SUPERVISOR.md](../firstmate/SUPERVISOR.md#per-task).

## Lifecycle verifier receipts

With `{"lifecycle":{...}}` as the private verification config, `--run-id` is an opened lifecycle run
(`.cursor/bin/ak lifecycle open`) and `run-verify` writes its verification receipts, so a worker no longer does.
The config names `verifier_seat`, `implementer_seat`, `excluded_lineage` (which must include the
implementer seat), `environment` (`id`, and `secrets_policy` `none` or `test-only`), and `checks`, a map
from check id to `{"argv":[...],"supports":["AC-1"],"timeout_ms":1800000}`. `evidence_dir` defaults to
the runner evidence store when it contains the opened run, otherwise the worker's lifecycle evidence store, and `project` to `{"id":"<worker directory name>"}`. `serve`
refuses a verifier seat equal to the implementer seat or inside the excluded lineage. Ordinary
verification needs no charter. Structured enforcement uses the protected Runner's frozen ticket
and its state directory's `evidence/` store.

The caller names a configured check and an optional receipt id. The protected
endpoint accepts verification only under the supervisor token and verifies
the enrolled Linux worker identity and private state layout. For
each call the runner:

1. refuses a run opened under the unattended policy unless verifying a frozen structured obligation.
   Unattended runs still require their recorded phase commands. It also refuses a closed run, a dirty worker tree, an unknown
   check, a verifier seat that any `build-checks` record of the run names as its implementer, and an
   `implementer_seat` that none of those records names. A run with no seat-bearing `build-checks`
   record, such as one that only bypasses, cannot use runner verify;
2. clones the exact revision into its state directory (`git clone --shared --no-checkout`, then a
   detached checkout under isolated Git). In protected stores all commands
   run under Bubblewrap with a read-only export, cleared environment and no
   network. Checks there require an absolute runtime and the trusted files
   available in the export. Ordinary unprotected checks retain their existing
   environment handling;
3. refuses when the worker tree moved during the run. A check that times out records nothing;
4. stores the output under `<state-dir>/lifecycle-verify/` and a
   `runner-verifier-attestation` JSON document under `<state-dir>/attestations/`. The document names the
   seats, the excluded lineage, the argv, the exit status, the output digest, the revision and diff hash,
   the environment id, plus the host's platform, arch and release;
5. records a receipt with `created_by.role` [`verifier`](../../roles/verifier/ROLE.md), `isolation` `runner-attested` and the
   attestation's id and hash on the run's verify gate. A check with `required_results` derives its
   disposition using the supervisor's private version-3 readbacks from the
   exact export. Candidate process output is retained for review. It checks
   again that the run is still open, then records through the same gate function `.cursor/bin/ak lifecycle record
   --gate verify` uses, without that command's lane lock.

The reply names the receipt, the attestation path and hash, the exit status and the gate record. A
receipt that reuses an earlier receipt's id replaces it on the verify marker, unless the earlier one is
a failure recorded at the same snapshot. The attestation adds no
key or secret. An enforcing structured obligation checks the attestation and report bytes against
the frozen policy, check definition, and current subject. Runner readiness, ship, and delivery recheck the same obligation. Structured commands require
an enrolled, unprivileged Linux worker, Bubblewrap and private state owned by
a distinct supervisor. Protected unattended phases must be replayed inside
that boundary to carry isolated provenance. Ordinary verifier commands
continue to run under the runner's identity. The configuration, observe mode and migration
procedure are in the source repository at `docs/evidence-readiness-plan.md`.
