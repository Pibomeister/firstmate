# ZFlow ENG-4619 exact-head proof receipt

This record captures repeatable maintainer-verification evidence for the proof-gated merge gate (`#420` / `ENG-4619`, hardened in `#445`) paired with AgentKit root/`bwrap` protected-isolation, readiness-probe, and admission-pilot verification (`#313`).
[`docs/configuration.md`](../configuration.md#bug-bot-merge-gate) owns the operator-facing merge-gate contract, and [`bin/fm-merge-gate.sh`](../../bin/fm-merge-gate.sh) owns the refusal contract, configuration schema, and verification-proof hooks.

## Environment

- Verification window (UTC): `2026-12-09T08:05:14Z` to `2026-12-09T08:10:47Z` (AgentKit `zflow-host-proof.v1` timestamp `2026-12-09T08:10:43Z`; FirstMate exact-head bundle recorded `2026-12-08T20:16:39Z` and SHA-256 manifest re-verified `2026-12-09T08:05:24Z`).
- Operating system and kernel: `Linux` `6.18.58.1-microsoft-standard-WSL2` (`x86_64`).
- Isolation and runtimes: `bubblewrap 0.11.1`, `bun 1.3.14`, `node v24.12.0`, `python 3.14.4`.
- Execution posture: read-only verification on clean detached checkouts, running FirstMate suites and AgentKit dependency installation inside `bwrap` with `/tmp` bound to a private `/var/tmp` scratch directory and running AgentKit `zflow_host_proof.sh` as `root` on the host (with inner `bwrap` sandboxes and a `/var/tmp` output directory).

## Audited `origin/main` SHAs and ancestry

| Repository | `origin/main` SHA | Commit subject | Verified ancestry (`git merge-base --is-ancestor`, `rc=0`) |
| --- | --- | --- | --- |
| `Pibomeister/firstmate` | `eabbdd86e1a19f6b81919120db49fe4d861ce76a` | `fix(bin): keep the watcher beacon fresh while stages return (#355)` | `#420` (`3f068b1b4e1b9dc1bec4df9f4489e8228d4e6baa`), `#445` (`b583c3b539ed1dd4dcb08964c96204c4610481f7`), `#355` (`eabbdd86e1a19f6b81919120db49fe4d861ce76a`) |
| `Pibomeister/agent-kit` | `a35808bf7ebbed172a38d70d4468ebab7c7e8ace` | `test: add fast in-process mutation baseline for core verdict and council rules (#323)` | `#313` (`444bbaee`), prior proof baseline (`d2f1c889`), and subsequent `#320` (`32ccc3b9`), `#321` (`bcfc2cc6`), and `#323` (`a35808bf`) |

## AgentKit `zflow-host-proof.v1` results (`a35808bf`)

The root/`bwrap` host-proof harness (`tools/evidence/zflow_host_proof.sh --supervisor-uid 1000 <out-dir>`) completed on `a35808bf7ebbed172a38d70d4468ebab7c7e8ace` with `ok: true` and `host_proof_rc=0`.

| Check | Result / counts | Exit code |
| --- | --- | ---: |
| Readiness probe - `uid0` supervisor | Pass | `0` |
| Readiness probe - `uid1000` supervisor | Pass | `0` |
| Readiness probe - negative bad state perm `0755` | Fail-closed (`reason_matched=true`) | `1` |
| Readiness probe - negative worker without `no-new-privs` | Fail-closed (`reason_matched=true`) | `1` |
| Protected isolation - `protected_command` | `1/1` pass (`0` fail, `0` skip) | `0` |
| Protected isolation - `behavior_policy` inside `bwrap` | `28/28` pass (`0` fail, `0` skip) | `0` |
| Protected isolation - restricted user-local `bun` control | Fail-closed (`2` pass, `26` fail, `0` skip, `26` probe-fail mentions) | `1` |
| Admission pilot (`admission_pilot.sh`) | `completed=true`, `implementation_matches_model=true`, `16/16` replays exact match (`production_treatment`: `16/16` correct, `0` false_accept, `0` false_block, `0` inconclusive vs `exit_zero_control`: `3` correct, `9` false_accept, `0` false_block, `4` inconclusive; `observe_evaluation`: `legacy` `1/2`, `observe` `2/2`, `enforce` `2/2`) | `0` |
| SHA-256 manifest (`sha256sum -c receipts.sha256`) | `45/45` files verified (`summary.json` SHA-256 `67b63a029e13801953e57a65d71cf4641fe12c43b1e79edd939054b389fd950d`) | `0` |

## FirstMate `#420` proof suite results (`eabbdd86`)

All six focused proof suites and both repository structural gates passed on `eabbdd86e1a19f6b81919120db49fe4d861ce76a` inside `bwrap` with zero failures.

| Suite or gate | Command | Result / counts | Exit code |
| --- | --- | --- | ---: |
| `fm-merge-gate` | `bash tests/fm-merge-gate.test.sh` | `49/49` TAP assertions pass | `0` |
| `fm-agent-kit-pin` | `bash tests/fm-agent-kit-pin.test.sh` | `12/12` TAP assertions pass | `0` |
| `fm-watcher-readiness` | `bash tests/fm-watcher-readiness.test.sh` | `7/7` TAP assertions pass | `0` |
| `fm-live-lab-isolation` | `bash tests/fm-live-lab-isolation.test.sh` | `5/5` TAP assertions pass | `0` |
| `fm-state-verify` | `bash tests/fm-state-verify.test.sh` | `7/7` TAP assertions pass | `0` |
| `fm-formal-fleet-lock` | `bash tests/fm-formal-fleet-lock.test.sh` | `5/5` TAP assertions pass | `0` |
| Proof-suite total | 6 TAP test suites | `85/85` TAP assertions pass (`0` fail) | `0` |
| Coverage gate | `bin/fm-test-run.sh --check-coverage` | `FM_TEST_COVERAGE ok total=469 parallel=26 serial=426 herdr=17` | `0` |
| Documentation gate | `bin/fm-doc-audience-check.sh` | `fm-doc-audience-check: ok surfaces=389 local_links=2281` | `0` |
| SHA-256 manifest (recorded evidence bundle) | `sha256sum -c receipts.sha256` | `11/11` files verified (`summary.txt` SHA-256 `384e92964f9f3c42792e87b20715c5c73e3affa45ad57d27253eef3c24edaa4b`) | `0` |

## Reproduction

Run the FirstMate proof suites and repository gates on a clean checkout inside `bwrap` with a private `/tmp` bind:

```sh
WORK="$(mktemp -d /var/tmp/zflow-firstmate-proof.XXXXXX)"
mkdir -p "$WORK/tmp"
bwrap --dev-bind / / --bind "$WORK/tmp" /tmp -- env TMPDIR=/tmp bash -lc '
  set -euo pipefail
  cd "<firstmate-checkout>"
  git merge-base --is-ancestor 3f068b1b4e1b9dc1bec4df9f4489e8228d4e6baa HEAD
  git merge-base --is-ancestor b583c3b539ed1dd4dcb08964c96204c4610481f7 HEAD
  for t in \
    tests/fm-merge-gate.test.sh \
    tests/fm-agent-kit-pin.test.sh \
    tests/fm-watcher-readiness.test.sh \
    tests/fm-live-lab-isolation.test.sh \
    tests/fm-state-verify.test.sh \
    tests/fm-formal-fleet-lock.test.sh; do
    bash "$t"
  done
  bin/fm-test-run.sh --check-coverage
  bin/fm-doc-audience-check.sh
'
```

Run the AgentKit `zflow-host-proof.v1` harness as `root` from the AgentKit checkout root after installing frozen dependencies inside `bwrap` (leaving `$WORK/out` uncreated and `$WORK` world-traversable as required by `zflow_host_proof.sh`):

```sh
WORK="$(mktemp -d /var/tmp/zflow-agentkit-proof.XXXXXX)"
chmod 0755 "$WORK"
mkdir -p "$WORK/tmp"
bwrap --dev-bind / / --bind "$WORK/tmp" /tmp -- env TMPDIR=/tmp bash -lc '
  set -euo pipefail
  cd "<agent-kit-checkout>"
  git merge-base --is-ancestor 444bbaee HEAD
  bun install --frozen-lockfile
'
(
  cd "<agent-kit-checkout>"
  env -u TMPDIR -u SUDO_UID -u AK_TEST_PROTECTED_WORKER_PID \
    bash tools/evidence/zflow_host_proof.sh --supervisor-uid 1000 "$WORK/out"
)
(cd "$WORK/out" && sha256sum -c receipts.sha256)
```
