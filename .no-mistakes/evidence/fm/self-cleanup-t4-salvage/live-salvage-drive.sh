#!/usr/bin/env bash
# Live drive of bin/fm-salvage.sh against a disposable lab home, real Git
# repositories and a fake ssh that runs the remote command in a local folder
# standing in for the owner's second machine. Independent of tests/fm-salvage.test.sh.
set -u
REPO=${1:?worktree}
SALVAGE="$REPO/bin/fm-salvage.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); LAB=$(cd "$LAB" && pwd -P)
trap 'rm -rf "$LAB"' EXIT
"$REPO/bin/fm-lab-home.sh" create "$LAB" >/dev/null 2>&1 || mkdir -p "$LAB/state" "$LAB/data" "$LAB/config" "$LAB/projects"
mkdir -p "$LAB/state" "$LAB/data" "$LAB/config" "$LAB/projects"
G() { git -c user.name=dev -c user.email=dev@example.invalid -c init.defaultBranch=main "$@"; }
FAKEBIN="$LAB/fakebin"; mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/ssh" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done
host=$1; shift
echo "ssh-to:$host" >> "$LAB_SSH_LOG"
mkdir -p "$LAB_REMOTES/$host"; cd "$LAB_REMOTES/$host" || exit 255
sh -c "$*"; rc=$?
[ "${CORRUPT:-}" != 1 ] || find . -name '*.bundle' -exec sh -c 'printf x >> "$1"' _ {} \;
exit $rc
EOF
chmod +x "$FAKEBIN/ssh"
export LAB_SSH_LOG="$LAB/ssh.log" LAB_REMOTES="$LAB/remotes"
PASS=0; FAILN=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAILN=$((FAILN+1)); }

# setup <name>: origin with a 6000-line file (so edits deltify), a gate mirror
# remote named no-mistakes, a main clone and a task copy.
setup() {
  D="$LAB/$1"; mkdir -p "$D"
  ORIGIN="$D/origin.git"; GATE="$D/gate.git"; CLONE="$LAB/projects/$1"; WT="$D/copy"
  G init -q --bare "$ORIGIN"; G init -q --bare "$GATE"
  G clone -q "$ORIGIN" "$CLONE" 2>/dev/null
  for i in $(seq 1 6000); do echo "line $i of the big file $((i*7919 % 1000))"; done > "$CLONE/big.txt"
  printf 'readme\n' > "$CLONE/README.md"; printf '*.log\nnode_modules/\n' > "$CLONE/.gitignore"
  printf 'delete me\n' > "$CLONE/old.txt"
  G -C "$CLONE" add -A; G -C "$CLONE" commit -q -m base; G -C "$CLONE" push -q origin main 2>/dev/null
  G -C "$CLONE" remote add no-mistakes "$GATE"
  G -C "$CLONE" worktree add -q -b fm/$1 "$WT" 2>/dev/null
  printf 'kind=ship\nproject=%s\nworktree=%s\nbranch=fm/%s\n' "$CLONE" "$WT" "$1" > "$LAB/state/$1.meta"
  printf 'second-mac\n' > "$LAB/config/salvage-host"
}
state() { (cd "$WT" && find . -path ./.git -prune -o -type f -exec cksum {} + | LC_ALL=C sort
  git rev-parse HEAD; git status --porcelain=v1 --untracked-files=all --ignored; cksum "$(git rev-parse --git-path index)"); }
run() { RC=0; OUT=$(env -u NO_MISTAKES_GATE FM_HOME="$LAB" PATH="$FAKEBIN:$PATH" "$@" bash "$SALVAGE" "$TASK" 2>&1) || RC=$?; echo "  [exit $RC] $OUT"; }
field() { sed -n "s/^$1=//p" "$LAB/data/salvage/$TASK/receipt" 2>/dev/null | head -n1; }

echo "== S1 dirty copy: unpushed commits (one pushed only to the gate mirror), deltified edits, deletions, new files, binary, ignored"
TASK=s1; setup s1
sed -i.bak 's/^line 3000 .*/line 3000 CHANGED in unpushed commit/' "$WT/big.txt"; rm "$WT/big.txt.bak"
G -C "$WT" commit -q -am "unpushed edit"
G -C "$WT" push -q no-mistakes fm/s1 2>/dev/null   # gate mirror only, must not count as saved
echo "another line appended in the working tree" >> "$WT/big.txt"
rm "$WT/old.txt"
mkdir -p "$WT/src/deep"; printf 'new module\n' > "$WT/src/deep/mod.py"
head -c 20000 /dev/urandom > "$WT/blob.bin"
printf 'staged\n' > "$WT/staged.txt"; G -C "$WT" add staged.txt
printf 'ignored\n' > "$WT/debug.log"; mkdir -p "$WT/node_modules/x"; printf 'dep\n' > "$WT/node_modules/x/i.js"
before=$(state); run
[ "$RC" = 0 ] && ok "S1 salvage exits 0" || bad "S1 salvage exit $RC"
[ "$(state)" = "$before" ] && ok "S1 copy byte-identical after salvage (files, HEAD, status, index)" || bad "S1 copy changed"
[ "$(field result)" = verified ] && ok "S1 receipt result=verified" || bad "S1 receipt: $(cat "$LAB/data/salvage/s1/receipt" 2>&1)"
echo "  receipt:"; sed 's/^/    /' "$LAB/data/salvage/s1/receipt" 2>/dev/null
grep -q 'ssh-to:second-mac' "$LAB_SSH_LOG" && ok "S1 second copy sent to the configured host" || bad "S1 host not contacted"
sc=$(field second_copy); rb="$LAB_REMOTES/second-mac/${sc#second-mac:}"
cmp -s "$(field bundle)" "$rb" && ok "S1 second copy is byte-identical to the first" || bad "S1 second copy differs"
# Oracle: a fresh clone of origin plus the second copy ONLY, on a clean machine.
R="$LAB/restore-s1"; G clone -q "$ORIGIN" "$R" 2>/dev/null
G -C "$R" fetch -q "$rb" "refs/heads/salvage/s1:refs/heads/restored" 2>&1 && G -C "$R" checkout -q restored
d=$(diff -r -x .git -x debug.log -x node_modules "$WT" "$R" 2>&1)
[ -z "$d" ] && ok "S1 restored tree equals the copy's files (minus ignored)" || bad "S1 restore diff: $d"
[ ! -e "$R/debug.log" ] && [ ! -e "$R/node_modules" ] && ok "S1 ignored files not saved" || bad "S1 ignored saved"
[ "$(G -C "$R" rev-parse restored^)" = "$(G -C "$WT" rev-parse HEAD)" ] && ok "S1 snapshot commit sits on the copy's head" || bad "S1 parent wrong"
echo "  restored log:"; G -C "$R" log --format='    %h %an: %s' restored | head -3
echo "  repeat run on unchanged copy:"; run
[ "$RC" = 0 ] && ok "S1 repeat run reuses its own branch" || bad "S1 repeat exit $RC"

echo "== S2 pending rebase (real conflict)"
TASK=s2; setup s2
echo "upstream change" > "$CLONE/README.md"; G -C "$CLONE" commit -q -am up; G -C "$CLONE" push -q origin main 2>/dev/null
echo "copy change" > "$WT/README.md"; G -C "$WT" commit -q -am mine; G -C "$WT" fetch -q origin
G -C "$WT" rebase origin/main >/dev/null 2>&1; echo "  rebase in progress: $(ls -d "$(G -C "$WT" rev-parse --git-path rebase-merge)" 2>/dev/null)"
before=$(state); run
[ "$RC" = 1 ] && echo "$OUT" | grep -q REFUSED && ok "S2 refuses" || bad "S2 exit $RC"
[ "$(state)" = "$before" ] && ok "S2 copy byte-identical" || bad "S2 copy changed"
G -C "$CLONE" rev-parse -q --verify refs/heads/salvage/s2 >/dev/null && bad "S2 branch created" || ok "S2 no salvage branch written"
[ ! -s "$LAB/data/salvage/s2/receipt" ] && ok "S2 no receipt" || bad "S2 receipt exists"

echo "== S3 second copy checksum mismatch"
TASK=s3; setup s3; echo "edit" >> "$WT/README.md"
before=$(state); run CORRUPT=1
[ "$RC" = 1 ] && echo "$OUT" | grep -q "checksum" && ok "S3 refuses on checksum mismatch" || bad "S3 exit $RC"
[ "$(state)" = "$before" ] && ok "S3 copy byte-identical" || bad "S3 copy changed"
[ "$(field result)" != verified ] && ok "S3 no verified receipt" || bad "S3 verified receipt"

echo "== S4 real 51 MB file, no test seam"
TASK=s4; setup s4; head -c 53477376 /dev/zero > "$WT/huge.dat"
before=$(state); run
[ "$RC" = 1 ] && echo "$OUT" | grep -q "file limit" && ok "S4 refuses the 51 MB file" || bad "S4 exit $RC"
[ "$(state)" = "$before" ] && ok "S4 copy byte-identical" || bad "S4 copy changed"
echo "  seam limits ignored without FM_TEST_SEAM:"; rm "$WT/huge.dat"; head -c 4096 /dev/zero > "$WT/small.dat"
run FM_SALVAGE_MAX_FILE_BYTES=10
[ "$RC" = 0 ] && ok "S4 FM_SALVAGE_MAX_FILE_BYTES without the seam flag does nothing" || bad "S4 seam leak exit $RC"

echo "== S5 no host configured"
TASK=s5; setup s5; rm "$LAB/config/salvage-host"; echo "x" >> "$WT/README.md"; : > "$LAB_SSH_LOG"
before=$(state); run
[ "$RC" = 1 ] && echo "$OUT" | grep -q "no second-copy host" && ok "S5 refuses without a host" || bad "S5 exit $RC"
[ ! -s "$LAB_SSH_LOG" ] && ok "S5 no host contacted" || bad "S5 contacted a host"
[ "$(state)" = "$before" ] && ok "S5 copy byte-identical" || bad "S5 copy changed"
G -C "$CLONE" rev-parse -q --verify refs/heads/salvage/s5 >/dev/null && bad "S5 branch written" || ok "S5 no branch written"

echo "== S6 clean copy pushed to origin needs nothing"
TASK=s6; setup s6; printf 'second-mac\n' > "$LAB/config/salvage-host"; : > "$LAB_SSH_LOG"; run
[ "$RC" = 0 ] && echo "$OUT" | grep -q "nothing to save" && [ ! -s "$LAB_SSH_LOG" ] && ok "S6 nothing to save, no host contacted" || bad "S6 exit $RC"

echo "TOTAL pass=$PASS fail=$FAILN"
[ "$FAILN" = 0 ]
