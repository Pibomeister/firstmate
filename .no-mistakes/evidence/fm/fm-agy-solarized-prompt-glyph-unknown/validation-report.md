# AGY Solarized composer validation

The real AGY/Herdr scenarios passed on target `0a099092e5971034fda7a9dfbf0a3164f6500eb0`. Empty composers allow lifecycle control. Drafts and an unrelated overlay remain protected. Both targeted suites passed. The Bash 3.2 regression failed on the base and passed on the target. Test-phase verdict: go.

## Scope and environment

- Base: `cf6aff5cbf0f6a14db2215ae4e799aa09c581944`.
- AGY: the installed real CLI, version 1.5.22, using the existing machine login.
- ANSI surface: official Herdr 0.9.5, downloaded only inside the disposable worktree fixture. The GitHub asset digest matched SHA-256 `fb77c2232a05a8035421382c894392f4174e4e38a18e48af3dd0290157c3a7e2`.
- Named sessions: `fm-lab-agy-ansi-01m8` and the earlier plain-capture `fm-lab-agy-gate-01m8` on installed Herdr 0.7.4. Every session operation used `bin/fm-herdr-lab.sh`.
- The helper attached a real viewer with a nonzero 40-by-120 terminal grid. AGY data, configuration, nested Git fixture, and marked Firstmate home were disposable. No login, logout, credential-edit, pipeline, publication, or merge command was issued.
- The runtime checks executed the real Firstmate classifier and control scripts against real panes. The drafts and brief were synthetic local inputs. These results cover the disposable local lab.

## Runtime evidence

| Scenario | Observed result | Evidence |
| --- | --- | --- |
| Solarized empty input | The real blue `>` glyph was captured as `38;2;38;139;210`. The muted rewind hint was captured as `38;2;101;123;131`. The replacement also rendered the auto placeholder in muted base01 `38;2;101;123;131`. Auto placeholder, bare input, and rewind input read `empty`; the base classifier read `unknown` on the live blue-glyph input. | `live-driver.log`, `solarized-auto-dark.ansi`, `solarized-bare.ansi`, `solarized-rewind.ansi` |
| Draft retention | Text extending the documented placeholder read `pending`. Both `exit` and `relaunch` refused `/quit`. The entire draft, including `extra words`, remained visible. | `live-driver.log`, `solarized-draft-preserved.ansi` |
| Missing idle footer | A real `/help` overlay read `unknown`; `exit` refused input because emptiness was unproven. | `live-driver.log`, `agy-help-overlay.ansi` |
| Replacement and exit | `relaunch` stopped AGY, launched a real replacement, and reported `relaunched`. Native process information named AGY. The replacement produced a standalone `LAB READY` response and returned to an empty composer. A subsequent `exit` succeeded; process information then showed only Bash. | `live-relaunch.log`, `agy-relaunched.ansi` |

The HTML and PNG render the captured native ANSI excerpts, with account banners omitted. The PNG was opened and visually checked. It shows the actual captured text and colors rendered for review.

## Targeted checks

- `bin/fm-test-queue.sh run -- /bin/bash tests/fm-composer-lib.test.sh`: exit 0.
- `/bin/bash .validation-agy/regression.sh "$PWD/.validation-agy/base-composer.sh"`: the added Solarized behavior matrix failed on the base with `expected empty, got 'unknown'` (exit 1).
- `/bin/bash .validation-agy/regression.sh "$PWD/bin/fm-composer-lib.sh"`: exit 0. This direct local run used `/bin/bash` 3.2.57 and exercised the full focused matrix, including muted draft extensions, continuation text, identity, and footer refusal cases.
- `bin/fm-test-queue.sh run -- /bin/bash tests/fm-agy-harness.test.sh`: the first offloaded run failed because its shallow snapshot did not have the history that spawn fixtures require. The suite was rerun locally through the same queue with `FM_TEST_QUEUE_REMOTE_DISABLE=1`; exit 0 on the local rerun.
- `python3 .validation-agy/live-driver.py` and `python3 .validation-agy/relaunch-only.py`: all runtime scenarios passed after fixture corrections. Retained drivers are `live-driver.py` and `relaunch-only.py`.
- Browser evidence: `chrome-devtools-axi open`, `resize 1360 1250`, and `screenshot`, followed by visual inspection of `composer-live-evidence.png`.

## Setup recovery and teardown

Setup attempts are retained. The initial capture inherited `NO_COLOR=1` and `TERM=dumb`; the disposable launcher was corrected to emit truecolor. The rewind check needed an existing conversation rather than a fresh session. A disposable brief needed its required `# Task` section. An overlapping setup restart was interrupted and retried serially. The nested worker checkout stayed unchanged. These were fixture issues, and no product repair was made.

Browser startup succeeded after a workspace-local tool setup and retry. After the named bridge stopped, profile-owned orphan Chrome helpers were terminated using their exact profile path and process identity. See `browser-cleanup.log`.

Both Herdr sessions were stopped and deleted through the guarded helper. Each teardown returned exit 0 and passed its default-session fleet-state tripwire. A final session-list read confirmed both lab names absent. See `cleanup-receipt.txt` and `herdr-stop-*.log`.

No source or test changes were required. Guarded cleanup removed the disposable fixture after handling its read-only Git hook directory. `git status --short` and `git diff --exit-code` confirmed a clean worktree. The targeted AGY suite finished with exit 0; no checks or run-owned processes remain active.
