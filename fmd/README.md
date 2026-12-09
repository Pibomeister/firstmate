# fmd: the opt-in Firstmate supervision sidecar

fmd is a separate Rust program that reads the same state files the bash scripts write.
Bash stays the default and the fallback.
Nothing in this directory is needed to run Firstmate.
The crate uses only the Rust standard library, so a build needs cargo and no network.

## Build

Run `cargo build --release --manifest-path fmd/Cargo.toml` on each host that will run fmd.
The binary lands at `fmd/target/release/fmd`.
Binaries built on the host need no distribution step.
Do not commit `fmd/target/`.

## Modes

The home-local file `config/supervision` holds one line: `legacy`, `shadow`, or `fmd`.
A missing file or any other value means `legacy`.
`bin/fm-fmd-seam.sh` is the single reader of that file for bash callers.
`fmd mode --home <FM_HOME>` prints the same verdict from the Rust side.
Both readers take the raw first line with no trimming and honor `$FM_CONFIG_OVERRIDE`.

In `legacy`, the bash watcher is the only supervision path.
In `shadow`, bash stays authoritative and fmd output may be compared against it.
In `fmd`, a caller may defer to fmd only when `fm_fmd_defer` also finds a usable binary.
When the binary is absent, callers stay on bash.

## What this provides

`fmd open-decisions`, `fmd last-event`, `fmd meta`, `fmd snapshot`, `fmd beat`, and `fmd check` read `state/<id>.status`, `state/<id>.meta`, and `state/.last-watcher-beat`.
Every command is read-only: none writes to a home.
The binary counts for the seam only through `$FM_FMD_BIN` or this repo's `fmd/target/` builds, never through `PATH`.
Parity fixtures live under `fmd/fixtures/`.
They cover each rule where a looser reader would disagree with bash: exact correlation tokens, complete key tokens, empty `kind=`, symlinked status and meta files, CR bytes, and the `FM_CLASSIFY_*` verb and prefix overrides.

## Verification status

The crate has not been compiled or parity-checked on every host.
Before any home sets `config/supervision` to `shadow` or `fmd`, run `bin/fm-fmd-check.sh --build` on that host with cargo installed and require it to pass.
Until then, keep the default `legacy` mode.

## Contract check

Run `bin/fm-fmd-check.sh` after every change to the supervision scripts or to `fmd/`.
`--build` rebuilds the release binary, the one the seam prefers, before checking.
The check bounds each shared supervision script to at most one seam line.
The check compares fmd output with `bin/fm-classify-lib.sh` on the same fixtures.
The check runs `fmd check` on a fixture home, never on live fleet state.
Do not rewrite `fm-watch.sh`, `fm-crew-state.sh`, or `fm-spawn.sh` in place.

## Possible later work

A later change could replace per-home polling loops with an event-driven daemon.
Another could move dispatch admission checks into fmd.
Only paths that run per tick, per worker, or per tool call are worth compiling.
A soak harness could score wake precision and recall against injected events.
Fixes that need only bash stay plain bash.
