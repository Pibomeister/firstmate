# Agent-kit Cursor overlay

This directory vendors the [agent-kit](https://github.com/Pibomeister/agent-kit) Cursor host bundle so Cursor Cloud Agents and Cursor IDE agents in this repository load catalog skills, custom subagents, and `/super-review`.

There is no `ak install --host cursor`.
Cursor discovers `.cursor/skills/<id>/SKILL.md`, `.cursor/agents/<slug>.md`, and `.cursor/rules/*.mdc`.
Start review with `/super-review` and a mode of `full`, `readiness`, or `delta`.
`delta` stays inside an open run.
This overlay does not replace Firstmate's supervisor contract in the repository-root `AGENTS.md`.

## Pin

- Package: agent-kit `0.1.155`
- Source: https://github.com/Pibomeister/agent-kit
- Commit: `444bbaee025d72bf9bffbda09b231850fcb8c9da` (merge of PR #313)
- Host: `cursor`
- Profile: `core`

`isolated-review-context` is still `partial` upstream.
This overlay does not claim attested independent review or strict Cursor support.
Firstmate's tracked `.cursor/hooks.json` is not part of the bundle and must stay in place.

Recorded with `sha256sum .cursor/bin/ak .cursor/bin/ak.js .cursor/bin/ak-gate.mjs` at that commit.
`bin/fm-agent-kit-pin.sh` checks these three lines against the files on disk, enforces the
minimum proof-gate package version (`0.1.155`) and Bubblewrap v3 verification-proof contract
markers in `.cursor/bin/ak-gate.mjs`, and (when passed `--proof-gate <path>` or
`--merge-gate-config <path>`) refuses if a configured proof-gate `ak-gate.mjs` or
`ak_gate_sha256` pin diverges from the vendored overlay.

```
6df9b52c31bbd16e199349cee2c0ad33355e528199d978e88193ade79c63cfbc  .cursor/bin/ak
164075b9a12eff34a177b7af5f6ca53c75bfb98a323b76b973b7ca8c662104b5  .cursor/bin/ak.js
22f1806285515053fd9b5f0d0183478ca7e3645cf4530e665ff7587d70d35794  .cursor/bin/ak-gate.mjs
```

## Licenses

Licence and attribution files ship at [`.cursor/licenses/`](licenses/) under their original paths: `LICENSE`, `NOTICE`, `LICENSES/*`, and `provenance/licenses/*`.
That tree includes the Apache-2.0 `thedotmack_claude-mem` license and notice.
Vendor steps never write this repository's root `LICENSE`, `NOTICE`, or `LICENSES/`.

## super-review on a branch or pull request

1. Open a Cloud Agent (or IDE Agent) on the branch or PR.
2. Start `/super-review` with the mode (`full`, `readiness`, or `delta` inside an open run).
   An agent doing the work may start `full` and `readiness` (ADR-0013); that start is not approval.
3. For each reviewer seat, dispatch the matching subagent under `.cursor/agents/` (for example `reviewer-standards.md`, `reviewer-spec.md`, `code-review-security.md`).
   Each subagent has its own context window.
   Reviewer files set `readonly: true`.
4. The parent must not paste the author's narrative into a reviewer prompt.
   Isolation is conventional: Cursor does not attest excluded lineage.
5. Close findings only with independent verification evidence.
   The author does not sit a reviewer seat.

Project skills live in `.cursor/skills/<id>/SKILL.md`.
Type `/` in Agent chat and pick the skill, or let Agent load it from the description.
Human-started skills still require the turn to begin with `/<id>`.
Every authored catalog skill is under `.cursor/skills/`.
Every authored catalog role is a `.cursor/agents/<id>.md` subagent.
`.cursor-plugin/` is not vendored; Cloud Automations load the repository `.cursor/` overlay, not a local plugin install.

## Refresh

Clone agent-kit at the desired commit outside this repository, install bun dependencies, and build into an empty directory:

```sh
bun run ak build --host cursor --out /tmp/ak-cursor
```

`--out` refuses a directory that already holds non-bundle files.
Copy the overlay trees with `rsync -a` as `adapters/cursor/README.md` specifies (identical to CONTRACT §5): `skills/`, `agents/`, `rules/`, `roles/`, `references/`, `schemas/`, `templates/`, `bin/`, and `licenses/`.
Do not copy `.cursor/adapters/`; nothing in the vendored discovery trees links into that extra root.
The documented `cp -n` of `.cursor/catalog.yaml` will not replace an existing catalog; overwrite `.cursor/catalog.yaml` with the upstream file so the recorded version is not left stale.
Refresh the Package, Commit, and three `sha256sum` lines in this file from `.cursor/bin/ak`, `.cursor/bin/ak.js`, and `.cursor/bin/ak-gate.mjs`, then run `bin/fm-agent-kit-pin.sh` (and pass `--proof-gate <path>` or `--merge-gate-config <path>` when verifying against a live merge-gate configuration).
Preserve Firstmate's local `pstack` additions on refresh: `.cursor/catalog.d/pstack-verify.yaml`, the four `.cursor/skills/principle-*/SKILL.md` copies, `.cursor/licenses/provenance/adaptations.yaml`, the `NOTICE` overlay note, the `catalog.yaml` fragment comment and 40-entrypoint count, and both the four `principle-*` entries and `no_operation_exposed.note` counts in `.cursor/references/shared/policies/invocation.yaml`.
Merge a newly generated root `AGENTS.md` section rather than replacing Firstmate's supervisor contract.
Keep that overlay section a short pointer: it does not replace the supervisor contract, reviewer isolation is `partial`, and super-review runs as `/super-review full|readiness|delta` in Cursor sessions only.
Do not copy `.cursor-plugin/`, `.cursor/hooks.json`, or `.cursor/environment.json`.
Check for path collisions with Firstmate's existing `.cursor/` files before copying, and keep Firstmate's copies on a conflict.
