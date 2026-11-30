#!/usr/bin/env bash
# Live drive of bin/fm-host-reclaim.sh against a real Treehouse pool in a
# disposable HOME, plus a recording docker stub for apply.
set -u
WT=$1
L=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-reclaim-live.XXXXXX")" && pwd)
H=$L/home; mkdir -p $H/.no-mistakes/worktrees/x $L/bin
echo data > $H/.no-mistakes/worktrees/x/f
G="git -c user.name=t -c user.email=t@t"
git init -q -b main $L/repo; echo a > $L/repo/a; printf '*.log\n' > $L/repo/.gitignore
$G -C $L/repo add -A; $G -C $L/repo commit -qm init
git init -q --bare $L/origin.git; git -C $L/repo remote add origin $L/origin.git; git -C $L/repo push -q origin main
for i in 1 2 3 4 5 6; do (cd $L/repo && HOME=$H treehouse get --lease --root $H >/dev/null 2>&1); done
(cd $L/repo && HOME=$H treehouse status --json --root $H) | jq -r '.[].path' | while read p; do HOME=$H treehouse return "$p" --root $H >/dev/null 2>&1; done
P=(); while IFS= read -r x; do P+=("$x"); done < <(cd $L/repo && HOME=$H treehouse status --json --root $H | jq -r 'sort_by(.name|tonumber)|.[].path')
echo "== pool slots:"; printf '  %s\n' "${P[@]}"
touch "$(dirname "${P[2]}")/.fm-slot-owner"          # slot 3 claimed
echo junk > "${P[3]}/untracked.txt"                  # slot 4 dirty
(cd "${P[4]}" && echo x > b && $G add b && $G commit -qm unlanded)  # slot 5 unlanded
echo log > "${P[5]}/build.log"                       # slot 6 ignored-only -> removable
cat > $L/bin/docker <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$DOCKER_LOG"
case "$1 ${2:-}" in
 "system df") echo '{"Reclaimable":"0B (0%)","Type":"Images"}'; echo '{"Reclaimable":"5MB (100%)","Type":"Containers"}'; echo '{"Reclaimable":"9GB (100%)","Type":"Local Volumes"}'; echo '{"Reclaimable":"1GB","Type":"Build Cache"}';;
 "container prune") echo 'Total reclaimed space: 5MB';;
 "builder prune") echo 'Total reclaimed space: 1GB';;
esac
SH
chmod +x $L/bin/docker
export DOCKER_LOG=$L/docker.calls
echo; echo "== report (real docker, read-only):"; (cd $L && env -u TREEHOUSE_ROOT HOME=$H bash $WT/bin/fm-host-reclaim.sh report; echo "exit=$?")
echo; echo "== git state before report vs after: slot dirs present:"; for p in "${P[@]}"; do [ -d "$p" ] && echo "  present $p"; done
echo; echo "== apply (docker stub):"; (cd $L && env -u TREEHOUSE_ROOT HOME=$H PATH=$L/bin:$PATH bash $WT/bin/fm-host-reclaim.sh apply; echo "exit=$?")
echo; echo "== docker calls recorded:"; sed 's/^/  /' $DOCKER_LOG
echo; echo "== slot dirs after apply:"; for p in "${P[@]}"; do if [ -d "$p" ]; then echo "  present $p"; else echo "  GONE    $p"; fi; done
echo; echo "== second apply (idempotence):"; (cd $L && env -u TREEHOUSE_ROOT HOME=$H PATH=$L/bin:$PATH bash $WT/bin/fm-host-reclaim.sh apply; echo "exit=$?")
echo; echo "== apply with treehouse missing from PATH:"; (cd $L && env -u TREEHOUSE_ROOT HOME=$H PATH=$L/bin:/usr/bin:/bin bash $WT/bin/fm-host-reclaim.sh apply 2>&1; echo "exit=$?")
rm -rf "$L"; echo "lab removed"
