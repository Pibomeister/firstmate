# Fleet learnings (append-only, dated)

Format per entry: Lesson | Failure | Check/rule | Issue (when one exists).
Never edit or delete old entries; add a new dated entry to supersede one.
Keep every entry general: no person, company, project, customer, host, account, or terminal names, and no credential details.

## 2026-10-31 (from an overnight AFK scorecard)

### 1. Preflight readiness was guessed
- Failure: an AFK preflight reported ready without testing. Hard dependencies surfaced hours later: missing repo config and credentials, undeployed prerequisites, an outdated tool, and a score bar that current output could not reach.
- Rule: before the captain logs off, dry-run every goal's hard dependencies and record PASS/FAIL with evidence: tokens and credentials exist (never print values), installs and versions, deploys landed, repo config (required approvals and owners), sign-ins, and whether the score bar is reachable on current output. No PASS means not ready; batch every FAIL to the captain before AFK starts.
- Issue: https://github.com/Pibomeister/firstmate/issues/77

### 2. Self-servable work was parked for the captain
- Failure: a project missed its whole bar because a tool upgrade, a local runner setup, and work possible through an installed CLI were all parked as needing the captain, and supervision accepted those parks.
- Rule (park challenge): before parking, try with the tools and authority you have and record what you tried. Installed CLIs, tool upgrades and installs on dev machines, local credentials, sockets and daemons a tool can create or start, and opening PRs, reruns and reroutes through the project's configured delivery path are NOT sign-ins. True SSO/2FA sign-ins, credentials no tool can supply, new spend, releases, merges outside existing rules, and anything destructive, irreversible, or security-sensitive go to the captain; the captain escalation list in AGENTS.md still applies in full. Supervisors challenge every park ("could this be self-served?"). Blocked for more than 1 h means a self-serve path, a reroute, or an escalation to the captain.
- Issues: https://github.com/Pibomeister/firstmate/issues/78 and https://github.com/Pibomeister/firstmate/issues/63

### 3. Captain context churn
- Failure: captains restarted repeatedly overnight and auto-compacted, and one captain's self-estimate of remaining context was about five times too high.
- Failure: handoffs at every context cycle failed in four recorded ways: a limit was reached before the handoff was written, a successor never launched, an order was lost during a restart, and a handoff carried stale facts.
- Rule: on the same harness, Claude auto-compaction is the routine context reset.
  Measure context left externally (footer or auto-compact percentage, read by the watcher or leash), never by self-estimate.
  The early trigger near 15% context left is a capture step, not a handoff: file open work into durable records before the compaction, and re-check volatile facts from live records after it.
  Do a full handoff only for quota exhaustion, a harness switch, or a planned fresh start after about 4 compactions.
  Write a handoff early and incrementally, verify that the successor is live, carry every open order, and re-verify facts at pickup.
- Issues: https://github.com/Pibomeister/firstmate/issues/65 and https://github.com/Pibomeister/firstmate/issues/70

### 4. Late starts on one overloaded host
- Failure: work piled onto one machine until load was far above its ceiling, orphaned browser processes accumulated, and free disk ran low, while other capacity sat underused.
- Rule: distribute lanes across available machines and cloud at kickoff; set per-host caps on load, free disk and terminals; reap orphan processes each pass; disk under the floor pauses new launches.
- Issues: https://github.com/Pibomeister/firstmate/issues/79 , https://github.com/Pibomeister/firstmate/issues/67 and https://github.com/Pibomeister/firstmate/issues/68

### 5. Watchdog restart loop
- Failure: a network watchdog looped through 20+ restarts; an earlier version could not see a dead data plane behind a live daemon.
- Rule: test every watchdog against the failure modes it claims to catch before enabling it; use exponential backoff; cap restarts per window, then page instead of restarting.
- Issue: https://github.com/Pibomeister/firstmate/issues/80

### 6. Supervision gaps (heartbeat, stop verification, receipts)
- Failure: a required supervisor seat sat empty for hours, a worker kept pushing after a stop order while its captain reported it stopped, and a change merged without receipts or a tag before a release.
- Rules: required supervisor seats write heartbeats and the watcher alerts or relaunches when they go stale; verify a stop with gh (branch and PR heads unchanged) and process checks (pid gone) before reporting it done; no merge or publish without receipts for the exact head SHA; no release publish without a matching tag. Never push to upstream remotes from a fork run.
- Issues: https://github.com/Pibomeister/firstmate/issues/81 , https://github.com/Pibomeister/firstmate/issues/82 , https://github.com/Pibomeister/firstmate/issues/72 and https://github.com/Pibomeister/firstmate/issues/74

### 7. Gate-lock serialization and unpushed commits
- Failure: one global gate lock serialized every lane, committed work sat unpushed for over an hour, and reviews then hit stale heads.
- Rule: use gate locks per lane or a bounded pool; enter committed work into its configured delivery path promptly; alert when it waits there for more than 30 min.

### 8. Verdict script reported a pass on a rejection
- Failure: a review script's summary reported a pass while the final verdict was a rejection.
- Rule: parse verdicts strictly from one structured final field (exact enum); missing or ambiguous means reject; tests include a transcript that mentions a pass early and ends in rejection.

### 9. Input jams and a fix that never landed
- Failure: a captain's wake-ups sat unsent in its composer, and the push of the fix was rejected, so the fix stayed local.
- Rule: every doorbell or prompt send verifies submission (turn started) and retries; escalate a failed push of a fix to the captain within 1 h and reroute only through the project's configured delivery path; a change of account or remote needs the captain. Never leave the fix local without that escalation.
- Issue: https://github.com/Pibomeister/firstmate/issues/64

### 10. Prompts lost during restarts
- Failure: a nightly order landed during a captain restart and was never delivered, so its goals started hours late.
- Rule: queue inbound prompts durably; the new session drains and acks the queue on pickup; senders verify the ack and redeliver after any restart.
- Issue: https://github.com/Pibomeister/firstmate/issues/83

## 2026-11-11 (from a velocity audit)

### 1. Setup and install changes passed only in a warm worktree
- Failure: a setup or install change passed in the worker's existing warm worktree, where cached dependencies, generated files, and prior initialization hid a broken cold-start path on a fresh clone.
- Rule: before reporting a setup, bootstrap, or install change done, verify the documented setup flow end-to-end in a fresh clone (or clean temporary directory with no pre-seeded caches or local state), not only in the warm task worktree, and record the fresh-clone verification output.

## 2026-11-19 (from a nightly reflection)

### 1. One restart launched three successors
- Failure: one keep-alive restart started three sessions on the same prompt within 90 seconds.
- Failure: each session ran more than 150 commands and spawned its own reviewers, which tripled the spend on one assessment.
- Rule: a restart or keep-alive launcher is single-flight: before it launches, it checks whether a successor for the same prompt is already starting or live, and after it launches, it confirms exactly one successor session is running.
- Rule: when more than one successor is found, stop the extras before they start work, keep the one that holds the session lock, and report the duplicate launch.

### 2. Pickups were redirected to a session that could not take the lock
- Failure: an away-mode run and a successor pickup were each sent to a session that session start then refused, because another live session held the fleet lock.
- Failure: one pickup went ahead only after the holder's process was proven dead.
- Rule: before redirecting an away-mode run or a successor pickup to a session, run `FM_HOME=<that home> bin/fm-lock.sh status`.
- Rule: `lock: held by live harness pid <n>` means route the work to the holding session or wait for it to exit; never start a second supervisor there.
- Rule: `lock: stale` or `lock: free` means the receiving session may start: its ordinary lock acquisition reclaims a stale lock or takes a free one, and the session proceeds only after that acquisition verifies ownership.
- Rule: never delete lock files by hand to clear the way for a pickup.

### 3. Host-suite failures blamed on a change came from the session's environment
- Failure: host-suite cases failed with `this session does not own supervision` when run inside a live agent session, and passed in a clean environment on both the change and its base.
- Rule: when a host-suite case fails only inside a live agent session, rerun it under `env -i` (passing only `HOME`, `PATH`, and `TERM`) on both the change and its base before attributing the failure to the change.
- Rule: report a failure as caused by the change only when it fails in the clean environment on the change and passes there on the base.

## 2026-11-30 (from the leash and compaction reconciliation)

### 1. The leash and the compaction rule disagreed
- Failure: after auto-compaction became the routine reset, a leash still enforced "hand off at 15% context left, never compact", so a supervisor handed off 8 times in one day, once after 40 minutes.
- Failure: the 15% margin exists to write down open work before the reset, but no rule put that capture before new work, and a failed compaction had no stated fallback.
- Rule: this entry supersedes the rule of the 2026-10-31 entry 3 and is the one rule for the leash, the watchdog, and the session.
- Rule: measure context left externally (the trigger's reading, the footer, or the auto-compact percentage, read by the watcher or leash), never by self-estimate.
- Rule: at about 15% context left, capture first: before any new work, file every piece of open work that lives only in the chat into its durable record, then file anything new at once.
- Rule: on the same harness, auto-compaction is the routine reset; do not hand off or run `/compact` by hand in its place, and re-check volatile facts from live records after it.
- Rule: do a full handoff only when a compaction fails, for quota exhaustion, for a harness switch, or for the planned fresh start at the drift cap (after about 4 compactions, or when the context is already heavy right after a compaction).
- Rule: a handoff is the ledger plus a short in-flight note, never a continuation of an earlier handoff; it carries every open order, and the old session stops only after the new session acknowledges the handoff and takes the lock.
- Rule: a leash or watchdog checks that the ledger was current before the reset and that the session did not stall; a compaction is not a fault.
