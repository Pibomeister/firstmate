#!/usr/bin/env bash
# Host run request R2: a dedicated, new Colima profile for the Linux receiver.
# Never starts, stops or edits an existing profile. Mounts only the staging
# root into the VM. Records the previous docker context and a deterministic
# ownership marker so undo deletes only a profile created by this script.
# Needs network (Colima VM image download). Free; no account or spend.
# Undo: host/99-undo.sh colima
set -euo pipefail
ROOT="${FIXTURE_HOST_ROOT:-$HOME/factory-vfs-pilot}"
while [ "${ROOT%/}" != "$ROOT" ] && [ "$ROOT" != "/" ]; do
    ROOT="${ROOT%/}"
done
PROFILE=factory-vfs-pilot
STORE="${COLIMA_HOME:-$HOME/.colima}"
OWNER_MARKER="$ROOT/evidence/colima-profile-owner.txt"

if ! listing="$(colima list)"; then
    echo "colima list failed; refusing to start $PROFILE" >&2
    exit 1
fi
if [ -e "$STORE/$PROFILE" ] || [ -L "$STORE/$PROFILE" ] || \
    printf '%s\n' "$listing" | awk -v p="$PROFILE" 'NR>1 && $1 == p { found=1 } END { exit(found ? 0 : 1) }'; then
    echo "profile $PROFILE already exists; inspect it first" >&2
    exit 1
fi

mkdir -p "$ROOT/evidence"
docker context show > "$ROOT/evidence/docker-context-before.txt" 2>/dev/null || echo default > "$ROOT/evidence/docker-context-before.txt"
colima start --profile "$PROFILE" --arch aarch64 --vm-type vz --cpu 2 --memory 4 --disk 20 \
    --runtime docker --mount "$ROOT:w"
profile_path="$(CDPATH='' cd -P -- "$STORE" && printf '%s/%s' "${PWD%/}" "$PROFILE")"
marker_tmp="$OWNER_MARKER.tmp.$$"
printf 'owner=fleet/shared-workspace/phase0/host/20-colima-profile.sh\nprofile=%s\nroot=%s\nstore=%s\n' \
    "$PROFILE" "$ROOT" "$profile_path" > "$marker_tmp"
mv -f "$marker_tmp" "$OWNER_MARKER"
# colima switches the current docker context; put the previous one back and
# address the new VM only by its store-bound socket from here on.
docker context use "$(cat "$ROOT/evidence/docker-context-before.txt")" > /dev/null || true
docker -H "unix://$profile_path/docker.sock" info --format '{{.OSType}} {{.Architecture}} {{.KernelVersion}}' | tee "$ROOT/evidence/colima-docker-info.txt"
colima ssh --profile "$PROFILE" -- sh -c 'uname -a; ls -l /dev/fuse; cat /sys/kernel/security/lsm 2>/dev/null' | tee "$ROOT/evidence/colima-vm-facts.txt"
