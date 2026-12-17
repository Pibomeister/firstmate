# fmd shadow report

## Verdict

differences: 5 differences that are not timestamp-only, across 2 frames; shadow exit 0.

## Counts per class

| Class | Differences | Tasks |
|---|---|---|
| ownership | 1 | 1 |
| open-decisions | 1 | 1 |
| generation | 1 | 1 |
| unknown-state | 1 | 1 |
| action-eligibility | 1 | 1 |
| timestamp-only | 1 | 1 |
| unclassified | 0 | 0 |

## Budget

| Measure | Used | Budget |
|---|---|---|
| CPU share of one core | 0.070% (7 ms over 10000 ms) | 1% plus a 2 s start allowance |
| Largest cycle CPU (us) | 900 | - |
| Cycles | 2 | - |
| Frames | 2 | 5000 |
| Peak memory (bytes) | not supplied | 67108864 |

## Differences

| Class | Task | Field | Bash | fmd | First frame | Last frame | Frames |
|---|---|---|---|---|---|---|---|
| action-eligibility | lane1 | elig.terminal | yes | no | 000001 | 000001 | 1 |
| generation | lane2 | generation | 2 | 3 | 000001 | 000001 | 1 |
| open-decisions | lane1 | open.db | needs-decision pick db | absent | 000001 | 000001 | 1 |
| ownership | lane2 | owner | remote:m4 | local | 000001 | 000001 | 1 |
| timestamp-only | lane1 | last_at | 1796150100 | - | 000001 | 000001 | 1 |
| unknown-state | lane3 | kind | unknown | ship | 000001 | 000001 | 1 |

## Coverage

Tasks answered: 3.

| Not compared | Count |
|---|---|
| Tasks over the task cap, most at once | 0 |
| Changes dropped at the frame cap | 0 |
| Failed reads of the state directory | 0 |
| Changed tasks left when the run ended | 0 |
| Frames without fmd answers | 0 |

| Event | Count | Wakes |
|---|---|---|
| line | 1 | 1 |

| Answer field | Tasks where it held a non-default value |
|---|---|
| records | 1 |
| owner | 1 |
| own_open | 1 |
| open.* | 1 |
| generation | 2 |
| kind | 0 |
| last_verb | 3 |
| elig.terminal | 3 |
| elig.captain | 3 |
| elig.decision | 1 |
| elig.worker_wait | 1 |
| last_at | 2 |
