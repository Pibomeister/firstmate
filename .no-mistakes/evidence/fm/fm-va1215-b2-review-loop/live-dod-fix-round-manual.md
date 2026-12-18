# Definition of done
Delivery contract: mode=no-mistakes pr=manual
Ship branch: fm/dod-fix-task
This project's pull-request text is written by hand: the pipeline's `pr` step would rewrite the title and body you write on every validated push, so **no-mistakes runs here as a validation pass that pushes the branch**, and you then open the PR yourself.
Pass `--skip pr,ci` on every `no-mistakes axi run` for this task, and skip nothing else: `review`, `test`, `document`, `lint`, and `push` still run, and `ci` has no pipeline-opened PR to watch.
The task is complete only when committed on your branch.
When addressing review findings in a fix round, before fixing any finding: name its root cause, search the whole change for every instance of that root cause, fix all of them in the same round rather than only the flagged line, and list every fixed instance in your round report.
When the implementation is committed, append `working [at=<epoch>]: implementation committed, starting validation` to the status file and, without stopping or waiting for firstmate, start validation yourself in the same turn under the rules below: invoke /no-mistakes, or where your tool cannot load that skill, drive `no-mistakes axi run` directly from its `--help`.
That `working:` line is the handoff and not a stopping point; do not wait for a go from firstmate, which steers only a worker that has not started.
The run it starts validates and pushes the branch, so the run owns the push; that line is not a request to push from this copy.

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

When the run's outcome is passed, passed-with-skips, or passed-with-override, write the PR title and body yourself and publish them with `gh-axi`:
1. Write the PR body to a file of your own under the scratch location rule 2 names, and verify it with `head` before using it. Match the title and body style of the project's recent merged PRs and its contribution guide, in plain English for a reviewer who lacks your context, with no direct address, and keep any issue reference the captain's intent names.
2. Find the PR for your branch first (`gh-axi pr list --head <branch>`). If one exists, update its title and body with `gh-axi pr edit <number> --title '<title>' --body-file <path>`. Otherwise open it with `gh-axi pr create` from the branch the run pushed, ready for review, not a draft.
3. Never post a comment or review on the PR or on any other thread, and never rely on the pipeline for the PR text: it is yours on every push.
4. Wait for the PR's checks with `gh-axi pr checks <number> --watch`, under the ten-minute command limit as the driving block bounds its waits, and run the same command again whenever it returns with checks still pending. `gh-axi pr checks` exits 1 when the project reports no checks at all: that is not a failed check and needs no fix. If a check fails, commit the fix, drive a new run with the same `--skip pr,ci`, and update the PR text if the change affects it.
Then read the PR back from the forge and confirm it is not a draft (`gh-axi pr view <number>` must print `draft: no`, where <number> is the PR number from your PR URL); if it is a draft, mark it ready with `gh-axi pr ready <number>`.
A draft cannot be merged, so a done report on one leaves the merge unasked.
If your diagnosis split the reported bug, and you know of an earlier open PR for the same report - one named in your instructions or one you met while diagnosing; no forge search is required - settle that original PR in this lane before you report ready or declare a draft hold, and never leave it open and unmentioned.
Do not close it or comment on it: link it through your own PR body instead, naming the original's full URL and which defect each PR fixes.
Then append `note [at=<epoch>]: split from <original url> linked` to the status file, with the original's full URL, immediately before your ready `done:` line or your draft-hold `paused:` line.
Then append `done [at=<epoch>]: PR {url} checks green` and stop. You are finished.
That CI-ready `done:` is accepted only when this copy's HEAD - your latest commit - is one the /no-mistakes run pushed, so commit nothing after the last run; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append `paused [at=<epoch>]: {why the draft is held}` instead of done.
