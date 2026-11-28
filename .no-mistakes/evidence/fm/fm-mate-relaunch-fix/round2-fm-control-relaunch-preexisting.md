tests/fm-control-relaunch.test.sh case "the relaunch off opencode should complete" fails at HEAD af62965d in this gate worktree
and fails identically on unmodified origin/main 4eb52107 in the same worktree (round 1 evidence): mise reports
"config not trusted" under the test's overridden HOME, so node is unavailable and Claude trust pre-registration is refused.
Pre-existing and location-dependent; not caused by this PR. Not rerun this round per operator decision; CI owns it.
