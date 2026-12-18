# Definition of done
Delivery contract: mode=no-mistakes forge=gerrit shape=squash
Ship branch: fm/dod-fix-task
This project's review server is Gerrit: it has no pull requests and no forge CI the pipeline can watch, so **no-mistakes runs here as a review pass that ends at a ready branch**, and you then publish that branch as one change.
Pass `--skip push,pr,ci` on every `no-mistakes axi run` for this task, and skip nothing else: `review`, `test`, `document`, and `lint` are the whole point of the run.
Those three are the only steps that reach a forge, and skipping them is a supported outcome, not a degraded one.
The task is complete only when committed on your branch.
When addressing review findings in a fix round, before fixing any finding: name its root cause, search the whole change for every instance of that root cause, fix all of them in the same round rather than only the flagged line, and list every fixed instance in your round report.
When the implementation is committed, append `working [at=<epoch>]: implementation committed, starting validation` to the status file and, without stopping or waiting for firstmate, start validation yourself in the same turn under the rules below: invoke /no-mistakes, or where your tool cannot load that skill, drive `no-mistakes axi run` directly from its `--help`.
That `working:` line is the handoff and not a stopping point; do not wait for a go from firstmate, which steers only a worker that has not started.
The run it starts validates the branch; that line is not a request to publish.

Before starting a no-mistakes run, run `{run-worktree}/bin/fm-disk-alarm.sh --gate lane`.
A non-zero result means do not start that run.
Append a blocked status line carrying the script's own line, then stop, so the work can be placed on another host or cloud.
Before your handoff `working:` line and again before any later run on this branch, run the repository's own lint command (its no-mistakes `commands.lint`, or the one its contributor guide names) and the targeted tests that cover your change, sending any heavy suite through the machine-wide test line, and commit fixes for what they report.
That preflight only finds failures sooner: it never replaces, skips, or narrows a pipeline step, and the gate still runs in full.

You drive no-mistakes by responding to its gates, not by implementing fixes.
Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and `no-mistakes axi run --help` plus the `help` lines in each `axi` response are authoritative and version-matched to the installed binary.
When starting no-mistakes, pass `--intent` as only this brief's `## Captain's intent` subsection body, not its heading, plus any later words the captain actually said.
Preserve the actual words without adding speaker labels or direct address; the subsection heading supplies provenance outside the pipeline input.
For a legacy brief with no such subsection, include only words on lines marked `[captain] `, excluding that metadata prefix; never copy its mixed `# Task` wholesale.
If it has no provenance-marked captain words, stop and ask firstmate instead of starting no-mistakes.
Do not include `## Firstmate spec`, later Firstmate build constraints, or your own decisions and tradeoffs.
The `--intent` string you pass must be self-sufficient: that string plus the codebase must let a reader reconstruct roughly the same specification, without depending on a separate report, a PR, or context that lives only in this conversation.
When the captain's intent refers to a report, decision, or PR ("do items 1, 2, 3, and 7 of the report"), write the substance of the referenced items into `--intent` in the captain's terms, not only the pointer; that substance is the captain's ask by reference, while Firstmate's build instructions and your own decisions still stay out.
This replaces the no-mistakes skill's advice to enrich `--intent` with decisions and tradeoffs; that advice does not apply to Firstmate-dispatched work.
Do carry into `--intent` every decision the captain already made on this task, in the captain's words as firstmate relayed them - a later clarification, or the captain's answer to an earlier ask-user finding - so the reviewer does not raise again what the captain settled; a decision made by firstmate or by you is still not captain intent.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.
At a fix gate, answer every finding the gate shows in one `no-mistakes axi respond --action fix --findings <ids to fix> --ignore <ids to decline>` call, so one fix round covers them all instead of one finding per round.
Pass `--instructions` (or `--instructions-file`) with that fix call telling the fixer to name each finding's root cause before fixing, search the whole change for every instance of that root cause, fix all of them in the same round rather than only the flagged line, and list every fixed instance in its round report.
When the gate also holds ask-user findings, escalate them first with your choice for the gate's other findings in the snapshot's `other:` line; firstmate's decision then returns one exact response command that covers every finding, and you run it as that one round.
Once a run has pushed this branch, its head with every pipeline fix commit is the base for follow-up work: commit on top of it, never rebase, amend, squash, reset, or force-push it, and collect every follow-up fix you know of into commits before you start one run for all of them, not one run per fix.
The one exception is a captain-ordered supersession that firstmate steers you through, which replaces the obsolete work from its pre-invalidation base under that steer.
When `branch_sync` reports this branch diverged from or rewritten against the pipeline's published head, never archive, reset, or sync it by hand: run `{run-worktree}/bin/fm-pr-resync.sh dod-fix-task "$(git rev-parse --show-toplevel)" fm/dod-fix-task`; on exit 3 follow its monitoring-only lines, and on any other nonzero exit report a blocker with its output.

Start the run or answer a gate with `--wait 60s`, never shorter; handle any gate or outcome it already returned.
`error: wait of 1m0s elapsed` with exit 1 is the normal return while the run works, not a failure or an obstacle.
If its help says to re-run `no-mistakes axi run`, the response was recorded: arm the listener below.
If its help says to re-run `no-mistakes axi respond`, nothing was sent: confirm with `no-mistakes axi status` that the same gate is still parked, then send the same response again.
For a call killed with no output, `no-mistakes axi status` decides: a run still parked at the same gate and round still owes that response.
When the run is still working, arm its completion listener with `FM_HOME={run-worktree}/bin/.. {run-worktree}/bin/fm-procevent-no-mistakes.sh arm dod-fix-task`.
Only after the listener confirms it is armed, declare one paused wait naming the run and the next gate or outcome, then end your turn.
The existing watcher delivers the captured drive return through your steering inbox; do not poll the run, the inbox, or a background shell while waiting.
The wake is advisory for your task's current branch, not pinned to an earlier run id.
Before any gate response or ready report, reread current run evidence and refuse a stale captured result.
Keep both the captured source round and its inbox record unacknowledged until handling or ask-user escalation is durable; then acknowledge the source/sequence with the command in the message, then move the message into handled/.
Never replay an old `respond` on redelivery: if a response may already have been accepted and live evidence cannot establish what is owed, report a blocker instead of guessing.
Resolve the paused wait when handling is durable; re-arm and declare the next wait only when external pipeline work is underway.
An elapsed or interrupted drive attachment is not evidence the daemon died; the listener reattaches routine elapsed holds, while errors and unknown returns wake you for recovery.
That declared wait is true only while the run is still working: a run parked at a gate is waiting on you, not you on it.
So once a run of yours exists, read `no-mistakes axi status` before you declare a wait on it or end a turn with one standing - one read to learn who the run is waiting on, never a poll to wait with.
When it shows the run parked at a gate, do not declare a wait: answer the gate with `no-mistakes axi respond`, or escalate its ask-user findings under the first rule below and stop.
A wait you do declare is the wait on the confirmed completion listener attached to the run, never a promise to check the run later.
Recovery after an error or unknown wake follows rule 7, which owns the checks that decide when a pipeline block is real; the next wait is re-arming the listener, never a blocking reattach.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate using rule 6's ask-user format and stop.
  Firstmate applies `ask-user-authority` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with `no-mistakes axi respond` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- NEVER pass `--yes` (or `-y`) to `no-mistakes axi run` or `no-mistakes axi respond`. It is banned fleet-wide.
  It auto-resolves every gate including ask-user findings with no escalation, and answering your own ask-user finding is a hard rule violation.

Because `push` is skipped, the pipeline's fixes DO NOT arrive in your checkout: each fix round commits onto a branch inside no-mistakes' own local gate repository, and with no push nothing carries those commits back to you.
Your tree never goes dirty and nothing interrupts you, so a passed run whose fixes are still in the gate looks exactly like a passed run whose fixes you already have.
You may not publish until you have closed that gap:
1. After the run reaches its outcome, read `branch_sync.next_action` from `no-mistakes axi status`.
2. When its code is `recover_custody`, run the exact command that status prints - `no-mistakes axi sync --recover` - and confirm `branch_sync.state` comes back `custody_returned` on a clean tree. The printed command is authoritative if it differs. The `run_pipeline` next action status reports after recovery is not an instruction to run again: the recovered head is the one the passed run validated, so publish it.
3. Confirm with `git log` that `fm/dod-fix-task` now carries every fix commit the run made, whether or not step 2 was needed.
An unrecovered fix round is an unfinished task, never housekeeping: publishing without it is how the UNFIXED code reaches review.
Your ready report is refused while the run still holds your branch, while its outcome is missing or not passing, or while your HEAD's tree differs from the run's result.

When the run's outcome is passed, passed-with-skips, or passed-with-override and step 3 holds, publish.
The squashed change carries only the oldest commit's message, so the pipeline's own fix commits never reach the reviewer's description; your report is how they reach the captain.
After publishing and immediately before your ready report, append one line `note [at=<epoch>]: pipeline changes: {finding} - {fix it made}; {finding} - {fix it made}` to the status file, one short clause per finding the run fixed, taken from the run's `fixes` table and the gate findings its drive calls returned (`no-mistakes axi logs --step <step> --full` has the detail); write `note [at=<epoch>]: pipeline changes: none` when it fixed nothing.
Publish from this copy with `gerrit-axi`, never with `git push`:
1. Run `git fetch origin` so the server's branch tip is in this repository; `gerrit-axi` reads its base off the server and refuses when that tip is not here.
2. Run `gerrit-axi publish --squash --json`, adding `--branch <b>` only when the task names a target branch other than the server's default.
   It is one push to `refs/for/<branch>` that turns every commit since your branch left the server's branch into ONE change carrying the oldest commit's message, so that message is the review description: make it the one you want reviewed.
   It keeps any `Change-Id` a commit already carries and stamps one into the oldest commit when it has none, rewriting your local branch's messages only.
   Never edit, remove, or regenerate a `Change-Id`: a different one creates a different change and orphans the first one's review, while the same one adds a patch set to it.
   Never pass `--stack`: a stack of changes is not published from this fleet until it can be watched by its membership pinned when its watch is armed, and the watch follows exactly one change.
3. Read the record it prints: `ok` must be `true`, and the one row of its `changes` table is your change. Its `url` is the change URL; when `url` is null, write `https://<host>/c/<project>/+/<change>` from your `origin` remote's host and that row's `project` and `change`.
   A failure prints a typed error record instead; fix what it names and publish again, which updates the same change rather than creating another.
Then append `done [at=<epoch>]: PR {change url} published for review` to the status file and stop. You are finished.
That `done:` is accepted only when the change's current patch set on the server carries this copy's HEAD tree, so commit nothing after publishing; if you must change the work, commit it and publish again before reporting done.
A `done:` whose URL is not the canonical `https://<host>/c/<project>/+/<number>` change URL is refused.
There is no pull request, no `gh-axi` call, and no forge CI result to report: a human reviewer approves and submits the change on the server, and firstmate relays that outcome.
