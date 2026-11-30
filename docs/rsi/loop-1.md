# RSI loop 1

This page is the loop-1 record for recursive self-improvement of the Firstmate and AgentKit harnesses.
The change target is the harness: process, tools, memory, and review loops.
Model weights stay outside this loop.
`docs/documentation-audiences.json` classifies this page as maintainer verification.
The page stores the measurement window, the summary baselines, the drafted goals, the council result, and the before/after summary.
Per-pull-request rows stay outside the repository.
`bin/fm-rsi-measure.sh` owns the calculation.
`bin/fm-rsi-instrument.sh` fills the review-round and intervention fields that the calculation reads.

## Baselines

Hermes reported these figures for the week of 20 Nov 2026 through 27 Nov 2026.
This page stores that summary only.
The command re-read of the same window is in Before and after.
That re-read does not replace this table.

| Repository | Median open-to-merge | Target | Open pull requests older than 24 hours | Target |
| --- | --- | --- | --- | --- |
| Firstmate (`Pibomeister/firstmate`) | 15.99 hours | 12 hours or less | 22 of 27 | 16 or fewer |
| AgentKit (`Pibomeister/agent-kit`) | 2.34 hours | 2 hours or less | 1 of 2 | zero unexplained |

## Measurement method

Every reading uses the same command and names its own snapshot time.
The baseline window is `merged_at` in `[2026-11-20T06:00:00Z, 2026-11-27T06:00:00Z)`.
That interval is midnight to midnight in America/Chicago, from 20 Nov 2026 through 27 Nov 2026, end exclusive.
The command calls the open-to-merge duration open-to-land.
The script header owns that calculation, the aged-open rule, the class order, and the two instrument counts.
A caller reads forge records with `gh-axi` and passes one JSON file.
The command does not contact a forge.
Held work stays in the sample.
This loop does not land a pull request to move a figure.

The caller first puts a forge review count on each merged row.
One forge round is one submission whose state is `APPROVED`, `CHANGES_REQUESTED`, or `COMMENTED`.
`bin/fm-rsi-instrument.sh` then reads the Firstmate home and the no-mistakes state database, both read-only.
Its header owns the sources and the counting rules.
Where a no-mistakes run names the pull request and its review step ran, its review-step rounds replace the forge count.
A skipped or pending review step is not a measured review.
Where no such run exists, the forge count stays, and the row says so.
Intervention fields come from the task status, the steering inbox, and the dispatch ledger.
Cleanup keeps a copy of those task records that the instrument reads (`bin/fm-task-records.sh`).
A pull request with no surviving or kept task record keeps null intervention fields.
The measure command keeps a null instrument field out of the rate.

The window-end open set is every pull request created before `2026-11-27T06:00:00Z` that was not closed before that instant.
A pull request that was closed and later reopened is outside that reconstruction.
Class fields for that set were left null, because the forge does not keep the check state from that instant.
The live class lines use the later snapshot, where unknown mergeability was read again from the pull-request record before the class was assigned.
A null status rollup was passed as zero reported checks.

## Goals

G1. Firstmate median open-to-land time is 12 hours or less.
G2. The Firstmate aged-open count is 16 or fewer.
G3. AgentKit median open-to-land time is 2 hours or less.
G4. AgentKit aged-open rows whose class is unexplained are zero.
G5. Each window reports the review-round median and the maximum.
G6. Each window reports intervention-free completion, and a null field stays missing.

## Candidates

Option A is `bin/fm-rsi-measure.sh`.
It prints the median, the aged-open fraction, one class per aged-open row, the review-round median and maximum, and the intervention-free counts.
Option B would only mark the review cap of 3 that is already on the default branch.
Option C would only read steering and decision records.
Option A is the drafted recommendation.
It is not a council pick.
Options B and C leave the aged-open pile unclassified.
At the 2026-11-27T20:02:45Z snapshot, 13 of the 23 aged Firstmate pull requests are conflicts.
That count is input for loop 2.
It is not a reason to change the command this loop ships.

## Council decision

`bin/fm-watchdog.sh council --help` exits 2.
Its message is `fm-watchdog: unknown council option: --help`.
`bin/fm-watchdog.sh --help` exits 0 and prints `council --task <id> --key <key> [--home <path>] [--record-file <file>] [--revisit]`.
That form has no switch that selects a live convening.
The same help text says dry-run never returns an answer.
A live convening requires the home `decisions` value to be `act`.
An unset `decisions` follows `mode`.
The shared home config is `mode=dry-run` and has no `decisions` key.
The council command therefore returns dry-run and calls no seats.
On the goals and the three options it printed `council=dry-run answer=none record=none prior=0 seats=none`.
A live convening would call seats `claude:sonnet` and `agy:gemini-4-argon-high`.
That call would spend, and this loop's limits forbid spend.
This task does not change the shared watchdog config.
No council pick exists.
A live convening is pending the captain's decision, because it would spend.
Option A remains the drafted recommendation this branch implemented.

## Before and after

Both command readings use the baseline window.
The live open snapshot is `2026-11-27T20:02:45Z`.
The median matches the Hermes summary on both readings.
This loop does not land pull requests, so that match is a re-read, not an effect of the new command.

| Reading | Firstmate median | AgentKit median | Firstmate aged open | AgentKit aged open |
| --- | --- | --- | --- | --- |
| Hermes summary | 15.99 hours | 2.34 hours | 22 of 27 | 1 of 2 |
| Command at `2026-11-27T06:00:00Z` | 15.99 hours, n=28 | 2.34 hours, n=13 | 23 of 28 | 1 of 2 |
| Command at `2026-11-27T20:02:45Z` | 15.99 hours, n=28 | 2.34 hours, n=13 | 23 of 29 | 0 of 1 |

One Firstmate row separates the reconstructed window-end count from the Hermes 22 of 27.
The command does not adjust either figure to force a match.
AgentKit's window-end aged-open count matches the Hermes 1 of 2.

At `2026-11-27T20:02:45Z` the 23 aged Firstmate rows class as 13 conflict, 9 pending-checks, and 1 draft.
None of those rows is unexplained.
The one open AgentKit row is younger than 24 hours, so it has no class line.
Window-end class lines are not listed here, because those class fields were null.

The first readings used forge review submissions only:
Firstmate median 0.00, maximum 1, n=28, missing 0.
AgentKit median 0.00, maximum 0, n=13, missing 0.
Intervention-free completion was missing for all 28 Firstmate rows and all 13 AgentKit rows.

The producer re-read the same window at the `2026-11-27T20:02:45Z` snapshot.

| Instrument | Firstmate | AgentKit |
| --- | --- | --- |
| Review rounds, median and maximum | 3.00 and 23, n=28 | 0.00 and 13, n=13 |
| Rows with a run whose review step ran | 24 of 28 | 4 of 13 |
| Rows on the forge fallback | 4 of 28 | 9 of 13 |
| Intervention-free completion | 0 free of 1 completed, 27 missing | 0 free of 0 completed, 13 missing |

The one completed Firstmate row had 7 interventions before green.
The other rows are missing because cleanup removed their task status and steering records.
This home keeps no task status archive, so those records cannot be read again.
The AgentKit second mate home has no task records for the window.
That missing count is not a rate of zero.
The figures for new work fill in from kept task records, described below.

No AgentKit code change is in this loop.
The command reads caller-supplied rows for any repository.
Calling both commands from the goal digest is later work.

## Kept task records

Cleanup now keeps a copy of each task's status, steering records, and metadata, so new merged rows stop being missing.
Rows whose task was cleaned up before that change stay missing, because their records are gone.
The instrument no longer counts a steering record whose body begins `No-mistakes advisory completion`.
That record is the worker's own completion listener, not a supervisor, so each such delivery before green leaves the count.
A task whose metadata has no `pr=` line resolves by the `PR <url> checks green` done line instead.
The expected effect on `interventions_before_green` is lower counts for rows that waited on the completion listener, and zero for a ship that reached green with no decision, blocker, or supervisor steer.
Together with ship workers starting validation themselves, such a ship counts as intervention-free.

The reading uses the commands in `docs/rsi/loop-1-readings-2026-11-27.md` over a week of `merged_at` that starts after this change reaches the home.
In the measure output, the line `intervention_free repo=Pibomeister/firstmate free=<f> completed=<c> missing=<m>` is the figure.
Against the baseline line `intervention_free repo=Pibomeister/firstmate free=0 completed=1 missing=27`, the expected reading is `missing` falling toward rows cleaned up before the change, `completed` rising from 1, and `free` rising from 0.
`jq '.merged[] | {number, reached_green, interventions_before_green}'` over the instrument output gives the per-row counts behind it.
