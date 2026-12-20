#!/usr/bin/env bash
# Undo for the Phase 0 host run requests.
#   99-undo.sh container   remove receiver containers and image, only when the
#                          colima profile ownership marker matches
#   99-undo.sh colima      stop and delete ONLY the factory-vfs-pilot profile
#                          when its ownership marker matches, then restore the
#                          previous docker context
#   99-undo.sh native      validate the staging root, unmount exact mounts
#                          under it, then delete the staging root
#   99-undo.sh all         container, colima, native in that order
# The pre-existing Colima profile and everything outside ROOT are never touched.
set -uo pipefail
ROOT="${FIXTURE_HOST_ROOT:-$HOME/factory-vfs-pilot}"
while [ "${ROOT%/}" != "$ROOT" ] && [ "$ROOT" != "/" ]; do
    ROOT="${ROOT%/}"
done
PROFILE=factory-vfs-pilot
OWNER_MARKER="$ROOT/evidence/colima-profile-owner.txt"

validate_root() {
    local candidate="$1"
    case "$candidate" in
        ""|*..*|*//*|*/./*|*/.|*$'\n'*)
            echo "refusing unexpected root $candidate" >&2
            return 1
            ;;
        /?*/factory-vfs-pilot)
            ;;
        *)
            echo "refusing unexpected root $candidate" >&2
            return 1
            ;;
    esac
    if [ -L "$candidate" ]; then
        echo "refusing symlink root $candidate" >&2
        return 1
    fi
    return 0
}

colima_profile_owned() {
    [ -f "$OWNER_MARKER" ] && [ ! -L "$OWNER_MARKER" ] || return 1
    cmp -s "$OWNER_MARKER" - <<EOF
owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh
profile=$PROFILE
root=$ROOT
EOF
}

undo_container() {
    if ! colima_profile_owned; then
        echo "refusing to touch containers in colima profile $PROFILE: missing or mismatched ownership marker ($OWNER_MARKER)" >&2
        return 1
    fi
    for c in $(docker --context "colima-$PROFILE" ps -a --filter name=factory-vfs-pilot -q); do
        docker --context "colima-$PROFILE" rm -f "$c"
    done
    docker --context "colima-$PROFILE" image rm -f factory-vfs-pilot/receiver:phase0 2>/dev/null || true
}

undo_colima() {
    if ! colima_profile_owned; then
        echo "refusing to touch colima profile $PROFILE: missing or mismatched ownership marker ($OWNER_MARKER)" >&2
        return 1
    fi
    colima stop --profile "$PROFILE" 2>/dev/null || true
    colima delete --profile "$PROFILE" --force || return 1
    rm -f "$OWNER_MARKER"
    if [ -f "$ROOT/evidence/docker-context-before.txt" ]; then
        docker context use "$(cat "$ROOT/evidence/docker-context-before.txt")"
    fi
}

undo_native() {
    local real_root="" mounts="" umount_cmd="" m=""
    validate_root "$ROOT" || return 1
    if [ -d "$ROOT" ]; then
        real_root="$(cd -P "$ROOT" && pwd -P)" || return 1
        validate_root "$real_root" || return 1
    fi
    if ! mounts="$(mount | awk -v r1="$ROOT" -v r2="$real_root" '
        function under(mp, r) {
            return (r != "" && (mp == r || substr(mp, 1, length(r) + 1) == r "/"))
        }
        {
            idx = index($0, " on ")
            if (idx == 0) next
            mp = substr($0, idx + 4)
            sub(/ \([^()]*\)$/, "", mp)
            sub(/ type [^ ]+$/, "", mp)
            if (under(mp, r1) || under(mp, r2)) {
                print mp
            }
        }
    ' | LC_ALL=C sort -ru)"; then
        echo "failed to inspect active mounts for $ROOT" >&2
        return 1
    fi
    umount_cmd="$(command -v umount 2>/dev/null || printf '%s' /sbin/umount)"
    if [ -n "$mounts" ]; then
        while IFS= read -r m; do
            [ -n "$m" ] || continue
            if ! "$umount_cmd" "$m" 2>/dev/null; then
                "$umount_cmd" -f "$m" || return 1
            fi
        done <<< "$mounts"
    fi
    rm -rf "$ROOT"
}

case "${1:-}" in
    container) undo_container ;;
    colima) undo_colima ;;
    native) undo_native ;;
    all)
        rc=0
        undo_container || rc=1
        undo_colima || rc=1
        undo_native || rc=1
        exit "$rc"
        ;;
    *) sed -n '2,11p' "$0"; exit 2 ;;
esac
