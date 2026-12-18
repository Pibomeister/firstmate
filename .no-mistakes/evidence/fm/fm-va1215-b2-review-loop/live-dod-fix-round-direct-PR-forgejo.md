# Definition of done
Delivery contract: mode=direct-PR forge=forgejo
Ship branch: fm/dod-fix-task
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch.
When addressing review findings in a fix round, before fixing any finding: name its root cause, search the whole change for every instance of that root cause, fix all of them in the same round rather than only the flagged line, and list every fixed instance in your round report.
When it is implemented and committed, push your branch and open a PR with `tea` that is ready for review, not a draft.
Before you report done, read the PR back from the forge and confirm it is not a draft (`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>` must show `draft` as false, where <owner>/<repo> and <number> come from your PR URL); Forgejo marks a draft by a work-in-progress title prefix such as `WIP:`, so if it is a draft, remove that prefix with `tea pulls edit <number> --repo <owner>/<repo> --title '<title without the prefix>'`.
A draft cannot be merged, so a done report on one leaves the merge unasked.
If your diagnosis split the reported bug, and you know of an earlier open PR for the same report - one named in your instructions or one you met while diagnosing; no forge search is required - settle that original PR in this lane before you report ready or declare a draft hold, and never leave it open and unmentioned.
Close it, with a comment naming your PR, only when your PR fully replaces it and it is this task's own PR or the PR this task was dispatched to carry.
Otherwise link the two: comment on the original naming your PR and which defect each PR fixes, and comment on your PR naming the original.
Then append `note [at=<epoch>]: split from <original url> closed|linked` to the status file, with the original's full URL, immediately before your ready `done:` line or your draft-hold `paused:` line.
Then append `done [at=<epoch>]: PR {url}` to the status file and stop.
That `done:` is accepted only when this copy's HEAD - your latest commit - is pushed to your PR branch; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append `paused [at=<epoch>]: {why the draft is held}` instead of done.
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
