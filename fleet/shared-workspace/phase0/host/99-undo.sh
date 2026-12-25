#!/usr/bin/env bash
# Undo for the Phase 0 host run requests.
#   99-undo.sh container   remove receiver containers and image, only when the
#                          colima profile ownership marker matches
#   99-undo.sh colima      stop and delete ONLY the factory-vfs-pilot profile
#                          when its ownership marker matches, then restore the
#                          previous docker context
#   container and colima succeed as no-ops when neither profile nor marker exist
#   99-undo.sh native      validate the staging root, refuse while the colima
#                          ownership marker remains, unmount exact mounts
#                          under it, then delete the staging root
#   99-undo.sh all         container, colima, native in that order
# The pre-existing Colima profile and everything outside ROOT are never touched.
set -uo pipefail
ROOT="${FIXTURE_HOST_ROOT:-$HOME/factory-vfs-pilot}"
while [ "${ROOT%/}" != "$ROOT" ] && [ "$ROOT" != "/" ]; do
    ROOT="${ROOT%/}"
done
PROFILE=factory-vfs-pilot
STORE="${COLIMA_HOME:-$HOME/.colima}"
OWNER_MARKER="$ROOT/evidence/colima-profile-owner.txt"
OWNED_PROFILE_PATH=""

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
    local profile_path
    profile_path="$(CDPATH='' cd -P -- "$STORE" && printf '%s/%s' "${PWD%/}" "$PROFILE")" || return 1
    cmp -s "$OWNER_MARKER" - <<EOF || return 1
owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh
profile=$PROFILE
root=$ROOT
store=$profile_path
EOF
    OWNED_PROFILE_PATH="$profile_path"
}

colima_profile_absent() {
    local listing=""
    if [ -e "$STORE/$PROFILE" ] || [ -L "$STORE/$PROFILE" ]; then
        return 1
    fi
    listing="$(colima list 2>/dev/null)" || return 1
    ! printf '%s\n' "$listing" | awk -v p="$PROFILE" 'NR>1 && $1 == p { found=1 } END { exit(found ? 0 : 1) }'
}

# Returns 0 when the profile is ours, 2 when there is no profile and no marker
# (nothing to undo), and 1 (refuse) otherwise.
profile_gate() {
    if colima_profile_owned; then
        return 0
    fi
    if [ ! -e "$OWNER_MARKER" ] && [ ! -L "$OWNER_MARKER" ] && colima_profile_absent; then
        echo "no colima profile $PROFILE and no ownership marker; nothing to undo for $1"
        return 2
    fi
    echo "refusing to touch $1 of colima profile $PROFILE: missing or mismatched ownership marker ($OWNER_MARKER), or profile state unknown" >&2
    return 1
}

undo_container() {
    local rc=0
    profile_gate containers || rc=$?
    [ "$rc" -eq 0 ] || return $(( rc == 2 ? 0 : 1 ))
    local host="unix://$OWNED_PROFILE_PATH/docker.sock"
    for c in $(docker -H "$host" ps -a --filter name=factory-vfs-pilot -q); do
        docker -H "$host" rm -f "$c"
    done
    docker -H "$host" image rm -f factory-vfs-pilot/receiver:phase0 2>/dev/null || true
}

undo_colima() {
    local rc=0
    profile_gate profile || rc=$?
    [ "$rc" -eq 0 ] || return $(( rc == 2 ? 0 : 1 ))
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
    if [ -f "$OWNER_MARKER" ] && [ ! -L "$OWNER_MARKER" ]; then
        echo "refusing to delete $ROOT while colima ownership marker $OWNER_MARKER exists; run 99-undo.sh colima first" >&2
        return 1
    fi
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
    *) sed -n '2,13p' "$0"; exit 2 ;;
esac
