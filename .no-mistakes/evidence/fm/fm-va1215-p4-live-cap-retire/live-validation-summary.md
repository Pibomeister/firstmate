# Live validation: live-worker cap and task retirement

- Base: `a94fc493a7c7b5deb3aef38eec6d40d48a94b99f`
- Target: `25d966d49181a820966044a92b7ebdc373039afa`
- Surface: real Firstmate shell entry points in disposable homes and local Git repositories, with synthetic forge and endpoint CLI responses. No production fleet, real forge, credentials, or UI surface was touched.

## Intent-critical results

| Check | Result | Evidence |
|---|---|---|
| Base revision, `test_away_spend_cap_excludes_dead_endpoints_and_reports_truthfully` | Expected failure reproduced: cap 2 counted four records, including three dead endpoints | `base-cap-reproduction.log` |
| Target revision, admission and cap-recheck selectors | Pass: dead endpoints release capacity; live and unreadable endpoints retain it | `fm-branch-supervision-cap.log` |
| `bash tests/fm-afk-contract.test.sh` | Pass: finished and scout states, live/dead/unknown endpoint counting, and fail-safe behavior | `fm-afk-contract.log` |
| `bash tests/fm-teardown-retire.test.sh` | Pass: merged/closed retirement, preservation, adversarial refusals, GitLab/Forgejo, and damaged current tmux record | `fm-teardown-retire.log` |
| `bash tests/fm-backend-cmux.test.sh` | Pass: all-window liveness and ordinary-operation isolation from an unreadable sibling window | `fm-backend-cmux.log` |
| `bash tests/fm-task-records.test.sh` | Pass: archive path publication and existing archive safety contracts | `fm-task-records.log` |
| `bash tests/fm-control-relaunch.test.sh test_recorded_priority_preempts_a_full_away_cap_on_relaunch ...` | Priority scenario passed in the combined run | `fm-control-relaunch-cap.log` |
| `bash tests/fm-control-relaunch.test.sh test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint` | Pass when rerun without concurrent suite load | `fm-control-relaunch-single.log` |
| Real test-runner `--list --family pr-forge` and `--list --all` checks | Pass: retirement suite is in `pr-forge` and appears once in `--all` | `fm-test-run-mapping.log` |

## Additional affected-subject results

The following completed successfully: `fm-backend`, `fm-backend-paseo`, `fm-backend-rex`, `fm-backend-zellij`, `fm-control-full`, and `fm-tmux-agent-liveness`. Their transcripts are beside this report.

## Non-passing broad checks and limitations

- Initial machine-wide queue requests waited behind earlier tickets for over eight minutes without starting and were cancelled. The runbook's targeted-single-suite route was then used.
- The combined relaunch run passed its priority case but failed the following same-harness fake launch under concurrent load. The same-harness case passed when isolated; no product failure was reproduced.
- Broad `fm-teardown`, `fm-teardown-endpoint-safety`, `fm-test-run`, and Orca subject commands did not finish within their deadlines. A separate broad Orca attempt stopped in an unrelated review-card fixture when the host commit shield blocked its local commit. These incomplete broad checks are not cited as scenario passes, and this report does not claim a full-suite result.
- This is a CLI/runtime change with no UI surface, so command transcripts and persisted-state assertions are the appropriate reviewer-visible evidence; no screenshot was applicable.
