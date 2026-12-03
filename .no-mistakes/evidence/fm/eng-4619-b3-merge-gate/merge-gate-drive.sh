#!/usr/bin/env bash
set -u
ROOT=$1; cd "$ROOT"
. tests/lib.sh
GATE="$ROOT/bin/fm-merge-gate.sh"
REAL_JQ=$(command -v jq); REAL_SHASUM=$(command -v shasum); REAL_GREP=$(command -v grep); REAL_SQLITE3=$(command -v sqlite3)
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-gate-cases.XXXXXX")
HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; BASE_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; URL=https://github.com/example/repo/pull/7
eval "$(sed -n '18,231p' tests/fm-merge-gate.test.sh)"
show() { # name dir
  local name=$1 dir=$2 rc; run_gate "$dir"; rc=$?
  printf '%-44s exit=%s calls=%s | %s\n' "$name" "$rc" "$( [ -e "$dir/merge-calls" ] && wc -l <"$dir/merge-calls" | tr -d ' ' || echo 0)" "$(tr '\n' ' ' <"$dir/output")"
}
mkf() { printf '[{"filename":"%s","status":"modified","additions":1,"deletions":0,"patch":%s}]\n' "$1" "$(jq -Rs . <<<"$2")"; }
d=$(make_case clean); show "clean green PR" "$d"; echo "   merge call: $(cat $d/merge-calls)"
d=$(make_case sw-absent); rm $d/home/data/bug-bot/handoff/automerge; show "switch absent (default off)" "$d"
d=$(make_case sw-off); echo off > $d/home/data/bug-bot/handoff/automerge; show "switch written off (kill)" "$d"
d=$(make_case cfg-absent); rm $d/home/config/merge-gate.json; show "no private config" "$d"
d=$(make_case red); edit_record $d '.final_class="red"'; show "final_class red" "$d"
d=$(make_case stop); edit_record $d '.stop=true'; show "stopped run" "$d"
d=$(make_case redbydiff); edit_record $d '.red_reasons=["touches billing"]'; show "red-by-diff reason" "$d"
d=$(make_case redpath); mkf "src/billing/x.css" "+a" >$d/files.json; show "red path billing" "$d"
d=$(make_case unsupported); mkf "src/app.ts" "+a" >$d/files.json; show "unsupported path (positive scope)" "$d"
d=$(make_case sql); mkf "ui/a.css" '+await db.query("DELETE FROM sessions")' >$d/files.json; show "DELETE FROM in diff" "$d"
d=$(make_case sqltrunc); mkf "ui/a.css" '+truncate   table users;' >$d/files.json; show "lowercase TRUNCATE TABLE" "$d"
d=$(make_case droptable); mkf "ui/a.css" '+DROP TABLE x;' >$d/files.json; show "DROP TABLE" "$d"
d=$(make_case apply); mkf "ui/a.css" '+@apply truncate font-bold;' >$d/files.json; show "@apply truncate (ruled refuse)" "$d"
d=$(make_case frontend); mkf "ui/a.css" $'+<div className="truncate">\n+await api.deleteGroup(id); const ids = Array.from(set)\n+import x from "y"\n+filter: drop-shadow(0 0 1px red);' >$d/files.json; edit_json $d/files.json '.[0].additions=4'; edit_json $d/pr.json '.additions=4|.deletions=0'; show "frontend truncate/delete/from/drop-shadow" "$d"
d=$(make_case big); big=$(head -c 70000 /dev/zero | tr '\0' x); mkf "ui/a.css" "+DELETE FROM sessions"$'\n'"+$big" >$d/files.json; show ">64KB added after DELETE FROM" "$d"
d=$(make_case yellow-off); edit_record $d '.final_class="yellow"'; show "yellow when switch=green" "$d"
d=$(make_case yellow-on); edit_record $d '.final_class="yellow"'; echo green,yellow >$d/home/data/bug-bot/handoff/automerge; show "LOW yellow when switch=green,yellow" "$d"
d=$(make_case draft); edit_json $d/pr.json '.draft=true'; show "draft PR" "$d"
d=$(make_case noid); edit_json $d/pr.json '.title="Fix color"|.body=(.body|sub("TKT-1";"x"))'; edit_json $d/pr.json '.head.ref="fm/colors"'; show "no Linear ID" "$d"
d=$(make_case holdlabel); edit_json $d/pr.json '.labels=[{"name":"hold"}]'; show "hold label" "$d"
d=$(make_case holdcomment); echo '[{"body":"hold","user":{"type":"User"}}]' >$d/comments.json; show "hold comment" "$d"
d=$(make_case cr); printf '[{"state":"CHANGES_REQUESTED","user":{"type":"User","login":"h"},"commit_id":"%s"}]\n' $HEAD >$d/reviews.json; show "human changes requested" "$d"
d=$(make_case cired); edit_json $d/checks.json '.check_runs[0].conclusion="failure"'; show "required ci failed" "$d"
d=$(make_case cihead); edit_json $d/checks.json '.check_runs[1].head_sha="cccccccccccccccccccccccccccccccccccccccc"'; show "Integration check on other head" "$d"
d=$(make_case reviewblock); touch $d/review-block; show "independent review blocked" "$d"
d=$(make_case reviewnone); touch $d/review-unconfigured; show "no two-model review configured" "$d"
d=$(make_case skipreason); sqlite3 $d/nm/state.sqlite "UPDATE step_results SET skip_reason='x' WHERE step_name='test'"; show "pipeline step skipped/waived" "$d"
d=$(make_case lateoff); echo off > $d/race-late; show "kill switch flipped just before merge" "$d"
d=$(make_case latebase); echo base-tip > $d/race-late; show "base moved just before merge" "$d"
d=$(make_case queued); touch $d/merge-queued; show "merge-queue placement" "$d"
rm -rf "$TMP_ROOT"
