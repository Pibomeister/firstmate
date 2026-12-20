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

    mkdir -p "$stub_bin" "$home_dir"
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
    printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=factory-vfs-pilot\nroot=%s\n' "$root_dir" > "$cdir/fake-marker.txt"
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

    mkdir -p "$stub_bin" "$home_dir"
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
if [ "\${1:-}" = "--context" ] && [ "\${3:-}" = "info" ]; then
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
        expected="$(printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=factory-vfs-pilot\nroot=%s' "$root_dir")"
        if [ "$(cat "$marker")" != "$expected" ]; then
            printf '  unexpected marker contents: %s\n' "$(cat "$marker")" >&2
            ok=0
        fi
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

    # Repeat undo after marker removal must refuse and not call stop/delete again.
    : > "$colima_log"
    set +e
    out="$(PATH="$stub_bin:$PATH" HOME="$home_dir" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" colima 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || [ -s "$colima_log" ]; then
        printf '  repeat 99-undo.sh colima should refuse without calling colima (rc=%s, log=%s)\n' "$rc" "$(cat "$colima_log")" >&2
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

# 7. Container undo (alone and via all) refuses on an unowned profile without
#    touching docker containers/images or colima, and works on an owned one.
test_container_undo_ownership() {
    local name="container-undo-ownership"
    local cdir="$TMP_BASE/$name"
    local stub_bin="$cdir/bin"
    local root_dir="$cdir/factory-vfs-pilot"
    local marker="$root_dir/evidence/colima-profile-owner.txt"
    local colima_log="$cdir/colima.log"
    local docker_log="$cdir/docker.log"
    local scope out rc ok=1

    mkdir -p "$stub_bin"
    make_stub "$stub_bin/colima" <<EOF
#!/usr/bin/env bash
printf 'colima %s\n' "\$*" >> "$colima_log"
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

    for scope in container all; do
        for state in absent foreign; do
            rm -rf "$root_dir"
            mkdir -p "$root_dir/evidence"
            if [ "$state" = "foreign" ]; then
                printf 'owner=foreign-tool\nprofile=factory-vfs-pilot\n' > "$marker"
            fi
            : > "$colima_log"
            : > "$docker_log"
            set +e
            out="$(PATH="$stub_bin:$PATH" FIXTURE_HOST_ROOT="$root_dir" \
                bash "$HOST_DIR/99-undo.sh" "$scope" 2>&1)"
            rc=$?
            set -e
            if [ "$rc" -eq 0 ]; then
                printf '  99-undo.sh %s must refuse with %s marker (out=%s)\n' "$scope" "$state" "$out" >&2
                ok=0
            fi
            if ! printf '%s\n' "$out" | grep -q 'refusing to touch containers'; then
                printf '  99-undo.sh %s gave no container refusal message with %s marker: %s\n' "$scope" "$state" "$out" >&2
                ok=0
            fi
            if [ -s "$docker_log" ]; then
                printf '  99-undo.sh %s called docker with %s marker: %s\n' "$scope" "$state" "$(cat "$docker_log")" >&2
                ok=0
            fi
            if [ -s "$colima_log" ]; then
                printf '  99-undo.sh %s called colima with %s marker: %s\n' "$scope" "$state" "$(cat "$colima_log")" >&2
                ok=0
            fi
        done
    done

    rm -rf "$root_dir"
    mkdir -p "$root_dir/evidence"
    printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=factory-vfs-pilot\nroot=%s\n' "$root_dir" > "$marker"
    : > "$colima_log"
    : > "$docker_log"
    set +e
    out="$(PATH="$stub_bin:$PATH" FIXTURE_HOST_ROOT="$root_dir" \
        bash "$HOST_DIR/99-undo.sh" container 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '  99-undo.sh container failed on owned profile (rc=%s, out=%s)\n' "$rc" "$out" >&2
        ok=0
    fi
    if ! grep -qx 'docker --context colima-factory-vfs-pilot rm -f abc123' "$docker_log" \
        || ! grep -qx 'docker --context colima-factory-vfs-pilot image rm -f factory-vfs-pilot/receiver:phase0' "$docker_log"; then
        printf '  owned container undo missing expected docker calls: %s\n' "$(cat "$docker_log")" >&2
        ok=0
    fi
    if [ -s "$colima_log" ] || [ ! -f "$marker" ]; then
        printf '  owned container undo touched colima or the marker\n' >&2
        ok=0
    fi

    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
}

test_colima_preexisting_non_owned
test_colima_owned_create_and_undo
test_colima_failed_start_no_marker
test_native_sibling_mount_excluded
test_native_root_validated_before_unmount
test_native_failed_unmount_preserves_root
test_container_undo_ownership

printf 'summary: passed=%d failed=%d\n' "$PASSES" "$FAILS"
[ "$FAILS" -eq 0 ]
