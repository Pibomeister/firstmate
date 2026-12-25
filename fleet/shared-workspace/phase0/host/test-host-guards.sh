#!/usr/bin/env bash
# Stubbed behavior tests for Phase 0 host guard rails:
#   1. Colima ownership marker written by 20-colima-profile.sh on creation only,
#      and enforced by 99-undo.sh colima before any stop/delete.
#   2. Exact mount-path selection (no sibling prefix matching) and root
#      validation before any mount inspection or unmount in 99-undo.sh native.
#
# Runs offline with stubbed colima, docker, mount, and umount commands on PATH.
set -euo pipefail

HOST_DIR="$(cd "$(dirname "$0")" && pwd)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/phase0-host-guards.XXXXXX")"
trap 'rm -rf "$TMP_BASE"' EXIT

unset COLIMA_HOME
FAILS=0
PASSES=0

pass() {
    PASSES=$((PASSES + 1))
    printf 'PASS: %s\n' "$1"
}

fail() {
    FAILS=$((FAILS + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

make_stub() {
    local path="$1"
    cat > "$path"
    chmod +x "$path"
}

# 1. Pre-existing non-owned factory-vfs-pilot profile is refused by
#    20-colima-profile.sh (marker not created or overwritten) and left
#    untouched by 99-undo.sh colima (never calls colima stop/delete).
test_colima_preexisting_non_owned() {
    local name="colima-preexisting-non-owned"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local home_dir="$cdir/home"
    local root_dir="$cdir/factory-vfs-pilot"
    local marker="$root_dir/evidence/colima-profile-owner.txt"
    local colima_log="$cdir/colima.log"
    local docker_log="$cdir/docker.log"
    local out rc ok=1

    mkdir -p "$stub_bin" "$home_dir/.colima"
    : > "$colima_log"
    : > "$docker_log"

    make_stub "$stub_bin/colima" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "list" ]; then
    printf 'PROFILE              STATUS     ARCH       CPUS    MEMORY    DISK     RUNTIME\n'
    printf 'default              Running    aarch64    4       8GiB      60GiB    docker\n'
    printf 'factory-vfs-pilot    Running    aarch64    2       4GiB      20GiB    docker\n'
    exit 0
fi
printf 'colima %s\n' "\$*" >> "$colima_log"
exit 0
EOF

    make_stub "$stub_bin/docker" <<EOF
#!/usr/bin/env bash
printf 'docker %s\n' "\$*" >> "$docker_log"
exit 0
EOF

    # 1a: 20-colima-profile.sh must refuse and not create marker or call colima start.
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/20-colima-profile.sh" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        printf '  expected nonzero exit from 20-colima-profile.sh on existing profile\n' >&2
        ok=0
    fi
    if [ -e "$marker" ]; then
        printf '  20-colima-profile.sh must not write marker when refusing existing profile\n' >&2
        ok=0
    fi
    if [ -s "$colima_log" ]; then
        printf '  unexpected colima calls on refused create: %s\n' "$(cat "$colima_log")" >&2
        ok=0
    fi

    # 1b: If a non-matching marker file already exists, 20-colima-profile.sh must
    #     not overwrite it, and 99-undo.sh colima must refuse without stop/delete.
    mkdir -p "$root_dir/evidence"
    printf 'owner=foreign-tool\nprofile=factory-vfs-pilot\n' > "$marker"
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/20-colima-profile.sh" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || [ "$(cat "$marker")" != "$(printf 'owner=foreign-tool\nprofile=factory-vfs-pilot')" ]; then
        printf '  20-colima-profile.sh overwrote existing non-owned marker (rc=%s)\n' "$rc" >&2
        ok=0
    fi

    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" colima 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        printf '  99-undo.sh colima must refuse mismatched marker (out=%s)\n' "$out" >&2
        ok=0
    fi
    if grep -qE '^colima (stop|delete)\b' "$colima_log"; then
        printf '  99-undo.sh colima called stop/delete with mismatched marker: %s\n' "$(cat "$colima_log")" >&2
        ok=0
    fi

    # 1c: With marker absent, 99-undo.sh colima must refuse without stop/delete.
    rm -f "$marker"
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" colima 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        printf '  99-undo.sh colima must refuse when marker is absent (out=%s)\n' "$out" >&2
        ok=0
    fi
    if grep -qE '^colima (stop|delete)\b' "$colima_log"; then
        printf '  99-undo.sh colima called stop/delete with absent marker: %s\n' "$(cat "$colima_log")" >&2
        ok=0
    fi

    # 1d: Symlink marker pointing to matching content must also be refused.
    printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=factory-vfs-pilot\nroot=%s\nstore=%s/factory-vfs-pilot\n' "$root_dir" "$(cd "$home_dir/.colima" && pwd -P)" > "$cdir/fake-marker.txt"
    ln -s "$cdir/fake-marker.txt" "$marker"
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" colima 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || grep -qE '^colima (stop|delete)\b' "$colima_log"; then
        printf '  99-undo.sh colima accepted symlink marker (rc=%s, log=%s)\n' "$rc" "$(cat "$colima_log")" >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# 2. Owned profile created by 20-colima-profile.sh writes deterministic marker
#    and is cleanly stopped/deleted by 99-undo.sh colima, then refused on repeat.
test_colima_owned_create_and_undo() {
    local name="colima-owned-create-and-undo"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local home_dir="$cdir/home"
    local root_dir="$cdir/factory-vfs-pilot"
    local marker="$root_dir/evidence/colima-profile-owner.txt"
    local colima_log="$cdir/colima.log"
    local docker_log="$cdir/docker.log"
    local out rc ok=1

    mkdir -p "$stub_bin" "$home_dir/.colima"
    : > "$colima_log"
    : > "$docker_log"

    make_stub "$stub_bin/colima" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "list" ]; then
    printf 'PROFILE    STATUS     ARCH       CPUS    MEMORY    DISK     RUNTIME\n'
    printf 'default    Running    aarch64    4       8GiB      60GiB    docker\n'
    exit 0
fi
printf 'colima %s\n' "\$*" >> "$colima_log"
if [ "\${1:-}" = "ssh" ]; then
    printf 'Linux colima 6.12.0 aarch64\n'
fi
exit 0
EOF

    make_stub "$stub_bin/docker" <<EOF
#!/usr/bin/env bash
printf 'docker %s\n' "\$*" >> "$docker_log"
if [ "\${1:-}" = "context" ] && [ "\${2:-}" = "show" ]; then
    printf 'prev-context\n'
    exit 0
fi
if [ "\${1:-}" = "-H" ] && [ "\${3:-}" = "info" ]; then
    printf 'linux aarch64 6.12.0\n'
    exit 0
fi
exit 0
EOF

    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/20-colima-profile.sh" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '  20-colima-profile.sh failed on fresh profile (rc=%s, out=%s)\n' "$rc" "$out" >&2
        ok=0
    fi
    if [ ! -f "$marker" ] || [ -L "$marker" ]; then
        printf '  expected regular ownership marker at %s\n' "$marker" >&2
        ok=0
    else
        expected="$(printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=factory-vfs-pilot\nroot=%s\nstore=%s/factory-vfs-pilot' "$root_dir" "$(cd "$home_dir/.colima" && pwd -P)")"
        if [ "$(cat "$marker")" != "$expected" ]; then
            printf '  unexpected marker contents: %s\n' "$(cat "$marker")" >&2
            ok=0
        fi
    fi

    if ! grep -q "^docker -H unix://$(cd "$home_dir/.colima" && pwd -P)/factory-vfs-pilot/docker.sock info " "$docker_log"; then
        printf '  docker info did not target the owned profile socket: %s\n' "$(cat "$docker_log")" >&2
        ok=0
    fi

    : > "$colima_log"
    : > "$docker_log"
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" colima 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '  99-undo.sh colima failed on owned profile (rc=%s, out=%s)\n' "$rc" "$out" >&2
        ok=0
    fi
    if ! grep -qx 'colima stop --profile factory-vfs-pilot' "$colima_log"; then
        printf '  missing expected colima stop call: %s\n' "$(cat "$colima_log")" >&2
        ok=0
    fi
    if ! grep -qx 'colima delete --profile factory-vfs-pilot --force' "$colima_log"; then
        printf '  missing expected colima delete call: %s\n' "$(cat "$colima_log")" >&2
        ok=0
    fi
    if ! grep -qx 'docker context use prev-context' "$docker_log"; then
        printf '  previous docker context not restored: %s\n' "$(cat "$docker_log")" >&2
        ok=0
    fi
    if [ -e "$marker" ]; then
        printf '  ownership marker should be removed after successful delete\n' >&2
        ok=0
    fi

    # Repeat undo after marker removal, with the profile gone, is a no-op success.
    : > "$colima_log"
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" colima 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ] || [ -s "$colima_log" ]; then
        printf '  repeat 99-undo.sh colima should succeed without calling colima stop/delete (rc=%s, log=%s)\n' "$rc" "$(cat "$colima_log")" >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# 3. Failed colima start must not leave an ownership marker behind.
test_colima_failed_start_no_marker() {
    local name="colima-failed-start-no-marker"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local home_dir="$cdir/home"
    local root_dir="$cdir/factory-vfs-pilot"
    local marker="$root_dir/evidence/colima-profile-owner.txt"
    local rc ok=1

    mkdir -p "$stub_bin" "$home_dir"
    make_stub "$stub_bin/colima" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "list" ]; then
    printf 'PROFILE    STATUS\n'
    exit 0
fi
exit 1
EOF
    make_stub "$stub_bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'default\n'
exit 0
EOF

    set +e
    PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/20-colima-profile.sh" >/dev/null 2>&1
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || [ -e "$marker" ]; then
        printf '  failed colima start should exit nonzero and leave no marker (rc=%s)\n' "$rc" >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# 4. Native undo selects ONLY exact mount paths under ROOT (never prefix-matching
#    sibling mounts like factory-vfs-pilot-backup or device-field mentions).
test_native_sibling_mount_excluded() {
    local name="native-sibling-mount-excluded"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local root_dir="$cdir/factory-vfs-pilot"
    local sibling_dir="$cdir/factory-vfs-pilot-backup"
    local unrelated_dir="$cdir/unrelated"
    local umount_log="$cdir/umount.log"
    local owned_a="$root_dir/state/home-a/.vfs/run/p0-stopped-1/mnt"
    local owned_b="$root_dir/state/home-b/.vfs/run/p0-stopped-1/mnt"
    local out rc ok=1

    mkdir -p "$stub_bin" "$owned_a" "$owned_b" "$sibling_dir/mnt" "$unrelated_dir/mnt"
    printf 'keep-sibling\n' > "$sibling_dir/keep.txt"
    printf 'keep-unrelated\n' > "$unrelated_dir/keep.txt"
    : > "$umount_log"

    make_stub "$stub_bin/mount" <<EOF
#!/usr/bin/env bash
printf 'localhost:/ on %s/mnt (nfs, nodev, nosuid)\n' "$sibling_dir"
printf 'vfs on %s type fuse.vfs (rw,nosuid,nodev)\n' "$sibling_dir"
printf 'localhost:%s on %s/mnt (nfs, nodev, nosuid)\n' "$root_dir" "$unrelated_dir"
printf 'localhost:/ on %s (nfs, nodev, nosuid)\n' "$owned_a"
printf 'vfs on %s type fuse.vfs (rw,nosuid,nodev)\n' "$owned_b"
EOF

    make_stub "$stub_bin/umount" <<EOF
#!/usr/bin/env bash
printf 'umount %s\n' "\$*" >> "$umount_log"
if [ "\${1:-}" != "-f" ] && [ "\${1:-}" = "$owned_b" ]; then
    exit 1
fi
exit 0
EOF

    set +e
    out="$(PATH="$stub_bin:$PATH" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" native 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '  99-undo.sh native failed (rc=%s, out=%s)\n' "$rc" "$out" >&2
        ok=0
    fi
    if [ -n "$out" ]; then
        printf '  unexpected stderr/stdout from 99-undo.sh native: %s\n' "$out" >&2
        ok=0
    fi
    if ! grep -Fqx "umount $owned_a" "$umount_log"; then
        printf '  expected umount for owned mount A (%s); log:\n%s\n' "$owned_a" "$(cat "$umount_log")" >&2
        ok=0
    fi
    if ! grep -Fqx "umount -f $owned_b" "$umount_log"; then
        printf '  expected fallback umount -f for busy owned mount B (%s); log:\n%s\n' "$owned_b" "$(cat "$umount_log")" >&2
        ok=0
    fi
    if grep -Fq "$sibling_dir" "$umount_log"; then
        printf '  sibling mount was erroneously unmounted:\n%s\n' "$(cat "$umount_log")" >&2
        ok=0
    fi
    if grep -Fq "$unrelated_dir" "$umount_log"; then
        printf '  unrelated mount was erroneously unmounted:\n%s\n' "$(cat "$umount_log")" >&2
        ok=0
    fi
    if [ -e "$root_dir" ]; then
        printf '  staging root %s was not removed\n' "$root_dir" >&2
        ok=0
    fi
    if [ ! -f "$sibling_dir/keep.txt" ] || [ ! -f "$unrelated_dir/keep.txt" ]; then
        printf '  sibling or unrelated files were damaged\n' >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# 5. Native undo validates ROOT BEFORE inspecting mounts or calling umount/rm.
test_native_root_validated_before_unmount() {
    local name="native-root-validated-before-unmount"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local bad_dir="$cdir/unexpected-root"
    local link_parent="$cdir/link-parent"
    local call_log="$cdir/calls.log"
    local bad out rc ok=1

    mkdir -p "$stub_bin" "$bad_dir/mnt" "$link_parent"
    printf 'precious\n' > "$bad_dir/keep.txt"
    ln -s "$bad_dir" "$link_parent/factory-vfs-pilot"

    make_stub "$stub_bin/mount" <<EOF
#!/usr/bin/env bash
printf 'mount called\n' >> "$call_log"
printf 'localhost:/ on %s/mnt (nfs, nodev, nosuid)\n' "$bad_dir"
printf '/dev/disk1 on / (apfs, local)\n'
EOF

    make_stub "$stub_bin/umount" <<EOF
#!/usr/bin/env bash
printf 'umount %s\n' "\$*" >> "$call_log"
exit 0
EOF

    for bad in \
        "$bad_dir" \
        "$cdir/sub/../factory-vfs-pilot" \
        "/" \
        "/factory-vfs-pilot" \
        "$cdir//factory-vfs-pilot" \
        "$link_parent/factory-vfs-pilot"; do
        : > "$call_log"
        set +e
        out="$(PATH="$stub_bin:$PATH" FIXTURE_HOST_ROOT="$bad" \
            bash "$HOST_DIR/99-undo.sh" native 2>&1)"
        rc=$?
        set -e
        if [ "$rc" -eq 0 ]; then
            printf '  expected refusal for invalid root %s\n' "$bad" >&2
            ok=0
        fi
        if [ -s "$call_log" ]; then
            printf '  mount/umount ran before root validation for %s: %s\n' "$bad" "$(cat "$call_log")" >&2
            ok=0
        fi
        if printf '%s\n' "$out" | grep -q '/sbin/umount'; then
            printf '  /sbin/umount attempted before root validation for %s: %s\n' "$bad" "$out" >&2
            ok=0
        fi
    done

    if [ ! -f "$bad_dir/keep.txt" ]; then
        printf '  invalid root directory was modified\n' >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# 6. Native undo stops before rm -rf if unmounting an owned mount fails.
test_native_failed_unmount_preserves_root() {
    local name="native-failed-unmount-preserves-root"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local root_dir="$cdir/factory-vfs-pilot"
    local owned_m="$root_dir/state/home-a/.vfs/run/p0-stopped-1/mnt"
    local rc ok=1

    mkdir -p "$stub_bin" "$owned_m"
    printf 'keep
' > "$root_dir/keep.txt"

    make_stub "$stub_bin/mount" <<EOF
#!/usr/bin/env bash
printf 'localhost:/ on %s (nfs, nodev, nosuid)\n' "$owned_m"
EOF

    make_stub "$stub_bin/umount" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF

    set +e
    PATH="$stub_bin:$PATH" FIXTURE_HOST_ROOT="$root_dir"         bash "$HOST_DIR/99-undo.sh" native >/dev/null 2>&1
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || [ ! -f "$root_dir/keep.txt" ]; then
        printf '  failed unmount must exit nonzero and preserve root (rc=%s)
' "$rc" >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# Shared stubs for scope tests: colima list reflects $LIST_MODE (profile,
# empty, fail, fail-profile); colima delete fails when $DELETE_FAILS=1. Mutating calls are
# logged; list is not.
make_scope_stubs() {
    local stub_bin="$1" colima_log="$2" docker_log="$3"
    mkdir -p "$stub_bin"
    make_stub "$stub_bin/colima" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "list" ]; then
    case "\${LIST_MODE:-empty}" in
        fail) exit 1 ;;
        profile|fail-profile)
            printf 'PROFILE              STATUS\n'
            printf 'factory-vfs-pilot    Running\n'
            ;;
        *) printf 'PROFILE    STATUS\n' ;;
    esac
    [ "\$LIST_MODE" != fail-profile ] || exit 1
    exit 0
fi
printf 'colima %s\n' "\$*" >> "$colima_log"
if [ "\${1:-}" = "delete" ] && [ "\${DELETE_FAILS:-0}" = "1" ]; then
    exit 1
fi
exit 0
EOF
    make_stub "$stub_bin/docker" <<EOF
#!/usr/bin/env bash
printf 'docker %s\n' "\$*" >> "$docker_log"
if [ "\${3:-}" = "ps" ]; then
    printf 'abc123\n'
fi
exit 0
EOF
    make_stub "$stub_bin/mount" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
}

write_owned_marker() {
    mkdir -p "$1/evidence" "$2/.colima"
    printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=factory-vfs-pilot\nroot=%s\nstore=%s/factory-vfs-pilot\n' "$1" "$(cd "$2/.colima" && pwd -P)" > "$1/evidence/colima-profile-owner.txt"
}

# 7. Container and colima undo (alone and via all) refuse on an unowned or
#    unknown profile without any docker/colima mutation; owned container undo works.
test_container_undo_ownership() {
    local name="container-undo-ownership"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local home_dir="$cdir/home"
    local root_dir="$cdir/factory-vfs-pilot"
    local marker="$root_dir/evidence/colima-profile-owner.txt"
    local colima_log="$cdir/colima.log"
    local docker_log="$cdir/docker.log"
    local scope state out rc ok=1

    make_scope_stubs "$stub_bin" "$colima_log" "$docker_log"

    for scope in container colima all; do
        for state in listed-no-marker dir-no-marker foreign-marker legacy-marker list-fails; do
            rm -rf "$root_dir" "$home_dir"
            mkdir -p "$root_dir/evidence" "$home_dir"
            local list_mode=profile
            case "$state" in
                dir-no-marker) list_mode=empty; mkdir -p "$home_dir/.colima/factory-vfs-pilot" ;;
                legacy-marker)
                    mkdir -p "$home_dir/.colima"
                    printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=factory-vfs-pilot\nroot=%s\n' "$root_dir" > "$marker"
                    ;;
                foreign-marker) printf 'owner=foreign-tool\nprofile=factory-vfs-pilot\n' > "$marker" ;;
                list-fails) list_mode=fail ;;
            esac
            : > "$colima_log"
            : > "$docker_log"
            set +e
            out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" LIST_MODE="$list_mode" \
                FIXTURE_HOST_ROOT="$root_dir" bash "$HOST_DIR/99-undo.sh" "$scope" 2>&1)"
            rc=$?
            set -e
            if [ "$rc" -eq 0 ]; then
                printf '  99-undo.sh %s must refuse with %s (out=%s)\n' "$scope" "$state" "$out" >&2
                ok=0
            fi
            if ! printf '%s\n' "$out" | grep -q 'refusing to touch'; then
                printf '  99-undo.sh %s gave no refusal message with %s: %s\n' "$scope" "$state" "$out" >&2
                ok=0
            fi
            if [ -s "$docker_log" ] || [ -s "$colima_log" ]; then
                printf '  99-undo.sh %s mutated docker/colima with %s: %s %s\n' "$scope" "$state" "$(cat "$docker_log")" "$(cat "$colima_log")" >&2
                ok=0
            fi
        done
    done

    rm -rf "$root_dir" "$home_dir"
    mkdir -p "$home_dir"
    write_owned_marker "$root_dir" "$home_dir"
    : > "$colima_log"
    : > "$docker_log"
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" LIST_MODE=profile FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" container 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '  99-undo.sh container failed on owned profile (rc=%s, out=%s)\n' "$rc" "$out" >&2
        ok=0
    fi
    local owned_host
    owned_host="unix://$(cd "$home_dir/.colima" && pwd -P)/factory-vfs-pilot/docker.sock"
    if ! grep -qx "docker -H $owned_host rm -f abc123" "$docker_log" \
        || ! grep -qx "docker -H $owned_host image rm -f factory-vfs-pilot/receiver:phase0" "$docker_log"; then
        printf '  owned container undo missing expected docker calls: %s\n' "$(cat "$docker_log")" >&2
        ok=0
    fi
    if [ -s "$colima_log" ] || [ ! -f "$marker" ]; then
        printf '  owned container undo touched colima or the marker\n' >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# 8. Full undo is an idempotent success when no profile and no marker exist
#    (R2 never ran, or a previous full undo already succeeded).
test_all_nothing_to_undo() {
    local name="all-nothing-to-undo"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local home_dir="$cdir/home"
    local root_dir="$cdir/factory-vfs-pilot"
    local colima_log="$cdir/colima.log"
    local docker_log="$cdir/docker.log"
    local run out rc ok=1

    make_scope_stubs "$stub_bin" "$colima_log" "$docker_log"
    mkdir -p "$home_dir" "$root_dir/evidence"
    : > "$colima_log"
    : > "$docker_log"
    for run in first repeat; do
        set +e
        out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" LIST_MODE=empty FIXTURE_HOST_ROOT="$root_dir" \
            bash "$HOST_DIR/99-undo.sh" all 2>&1)"
        rc=$?
        set -e
        if [ "$rc" -ne 0 ]; then
            printf '  %s 99-undo.sh all should succeed with nothing to undo (rc=%s, out=%s)\n' "$run" "$rc" "$out" >&2
            ok=0
        fi
    done
    if [ -s "$docker_log" ] || [ -s "$colima_log" ]; then
        printf '  nothing-to-undo run mutated docker/colima: %s %s\n' "$(cat "$docker_log")" "$(cat "$colima_log")" >&2
        ok=0
    fi
    if [ -e "$root_dir" ]; then
        printf '  staging root should be removed when nothing else needs undoing\n' >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

# 9. Native undo never deletes the root (and thus the ownership marker) while
#    the marker remains: standalone, and in all after a failed colima delete.
test_native_preserves_marker() {
    local name="native-preserves-marker"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local home_dir="$cdir/home"
    local root_dir="$cdir/factory-vfs-pilot"
    local marker="$root_dir/evidence/colima-profile-owner.txt"
    local colima_log="$cdir/colima.log"
    local docker_log="$cdir/docker.log"
    local scope out rc ok=1

    make_scope_stubs "$stub_bin" "$colima_log" "$docker_log"
    mkdir -p "$home_dir"
    for scope in native all; do
        rm -rf "$root_dir"
        write_owned_marker "$root_dir" "$home_dir"
        set +e
        out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" LIST_MODE=profile DELETE_FAILS=1 \
            FIXTURE_HOST_ROOT="$root_dir" bash "$HOST_DIR/99-undo.sh" "$scope" 2>&1)"
        rc=$?
        set -e
        if [ "$rc" -eq 0 ]; then
            printf '  99-undo.sh %s must fail while the ownership marker remains (out=%s)\n' "$scope" "$out" >&2
            ok=0
        fi
        if [ ! -f "$marker" ]; then
            printf '  99-undo.sh %s deleted the ownership marker (out=%s)\n' "$scope" "$out" >&2
            ok=0
        fi
    done

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

test_colima_cross_store() {
    local cdir="$TMP_BASE/cross-store"
    local root="$cdir/factory-vfs-pilot" home_a="$cdir/a" home_b="$cdir/b"
    local marker="$root/evidence/colima-profile-owner.txt" scope store rc
    local PATH="$cdir/bin:$PATH" FIXTURE_HOST_ROOT="$root"
    export PATH FIXTURE_HOST_ROOT
    make_scope_stubs "$cdir/bin" "$cdir/colima.log" "$cdir/docker.log"
    mkdir -p "$home_a/.colima" "$home_b/.colima/factory-vfs-pilot"
    HOME="$home_a" LIST_MODE=empty bash "$HOST_DIR/20-colima-profile.sh" >/dev/null
    ln -s "$home_a/.colima" "$cdir/alias"
    if HOME="$home_a" COLIMA_HOME="$cdir/alias" bash "$HOST_DIR/99-undo.sh" container &&
        grep -q ' rm -f abc123$' "$cdir/docker.log"; then
        pass "same-store alias"
    else
        fail "same-store alias"
    fi
    cp "$marker" "$cdir/original"
    for store in home override; do
        local HOME="$home_b" COLIMA_HOME="" LIST_MODE=profile
        export HOME COLIMA_HOME LIST_MODE
        if [ "$store" = override ]; then
            HOME="$home_a"
            COLIMA_HOME="$home_b/.colima"
            LIST_MODE=empty
        fi
        for scope in create container colima all; do
            mkdir -p "$root/evidence"
            cp "$cdir/original" "$marker"
            : > "$cdir/colima.log"
            : > "$cdir/docker.log"
            rc=0
            if [ "$scope" = create ]; then
                bash "$HOST_DIR/20-colima-profile.sh" >/dev/null 2>&1 || rc=$?
            else
                bash "$HOST_DIR/99-undo.sh" "$scope" >/dev/null 2>&1 || rc=$?
            fi
            if [ "$rc" -eq 0 ] || [ -s "$cdir/colima.log" ] || [ -s "$cdir/docker.log" ] ||
                ! cmp -s "$marker" "$cdir/original"; then
                cat "$cdir/colima.log" "$cdir/docker.log" >&2
                fail "cross-store $store $scope"
            else
                pass "cross-store $store $scope"
            fi
        done
    done
}

test_colima_list_failure() {
    local mode cdir root
    for mode in fail fail-profile; do
        cdir="$TMP_BASE/list-$mode"
        root="$cdir/factory-vfs-pilot"
        mkdir -p "$cdir/home/.colima"
        make_scope_stubs "$cdir/bin" "$cdir/colima.log" "$cdir/docker.log"
        if PATH="$cdir/bin:$PATH" HOME="$cdir/home" LIST_MODE="$mode" FIXTURE_HOST_ROOT="$root" \
            bash "$HOST_DIR/20-colima-profile.sh" >/dev/null 2>&1 ||
            [ -s "$cdir/colima.log" ] || [ -e "$root/evidence/colima-profile-owner.txt" ]; then
            fail "colima-list-$mode"
        else
            pass "colima-list-$mode"
        fi
    done
}

# 11. The global colima-factory-vfs-pilot docker context can point at a
#     same-name profile in another store; container cleanup must only target
#     the socket of the marker-verified profile, never the shared context.
test_container_undo_ignores_foreign_context() {
    local cdir="$TMP_BASE/foreign-context"
    local root="$cdir/factory-vfs-pilot" home_a="$cdir/a" home_b="$cdir/b"
    local log="$cdir/docker.log" owned foreign scope rc
    mkdir -p "$cdir/bin" "$home_b/.colima/factory-vfs-pilot"
    make_scope_stubs "$cdir/bin" "$cdir/colima.log" "$cdir/unused.log"
    owned="unix://$(mkdir -p "$home_a/.colima" && cd "$home_a/.colima" && pwd -P)/factory-vfs-pilot/docker.sock"
    foreign="unix://$(cd "$home_b/.colima" && pwd -P)/factory-vfs-pilot/docker.sock"
    make_stub "$cdir/bin/docker" <<EOF
#!/usr/bin/env bash
target=default
case "\${1:-}" in
    --context) [ "\$2" = colima-factory-vfs-pilot ] && target="$foreign" || target="\$2"; shift 2 ;;
    -H) target="\$2"; shift 2 ;;
esac
printf '%s %s\n' "\$target" "\$*" >> "$log"
[ "\${1:-}" != ps ] || printf 'abc123\n'
exit 0
EOF
    for scope in container all; do
        rm -rf "$root"
        write_owned_marker "$root" "$home_a"
        : > "$log"
        rc=0
        PATH="$cdir/bin:$PATH" HOME="$home_a" LIST_MODE=profile FIXTURE_HOST_ROOT="$root" \
            bash "$HOST_DIR/99-undo.sh" "$scope" >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 0 ] && ! grep -q "^$foreign " "$log" &&
            grep -qx "$owned rm -f abc123" "$log" &&
            grep -qx "$owned image rm -f factory-vfs-pilot/receiver:phase0" "$log"; then
            pass "foreign-context $scope"
        else
            cat "$log" >&2
            fail "foreign-context $scope"
        fi
    done
}

test_colima_cross_store
test_container_undo_ignores_foreign_context
test_colima_list_failure
test_colima_preexisting_non_owned
test_colima_owned_create_and_undo
test_colima_failed_start_no_marker
test_native_sibling_mount_excluded
test_native_root_validated_before_unmount
test_native_failed_unmount_preserves_root
test_container_undo_ownership
test_all_nothing_to_undo
test_native_preserves_marker

printf 'summary: passed=%d failed=%d\n' "$PASSES" "$FAILS"
[ "$FAILS" -eq 0 ]
