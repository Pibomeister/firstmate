#!/bin/bash
# Live driver: sources the real bin/fm-blip-retry-lib.sh in an isolated TMPDIR.
LIB=$1/bin/fm-blip-retry-lib.sh
export TMPDIR=$(mktemp -d /tmp/fmblipL.XXXXXX)
echo "== S1 runaway 'yes x' with default 32 MiB cap"
s=$(date +%s)
out=$(bash -c ". '$LIB'; fm_blip_retry yes x" 2>"$TMPDIR/s1.err"); rc=$?
echo "rc=$rc stdout_bytes=${#out} secs=$(( $(date +%s)-s ))"; cat "$TMPDIR/s1.err"
echo "fm-blip-retry folders left: $(ls -d $TMPDIR/fm-blip-retry.* 2>/dev/null | wc -l)"
echo "== S1b runaway on stderr, small cap 1000"
FM_BLIP_RETRY_MAX_OUTPUT_BYTES=1000 bash -c ". '$LIB'; fm_blip_retry sh -c 'yes e >&2'" >/dev/null 2>"$TMPDIR/s1b.err"; echo "rc=$?"; tail -1 "$TMPDIR/s1b.err"; echo "stderr_bytes=$(wc -c <"$TMPDIR/s1b.err")"
echo "== S2 output exactly at cap passes through, rc preserved"
r=$(FM_BLIP_RETRY_MAX_OUTPUT_BYTES=10 bash -c ". '$LIB'; fm_blip_retry sh -c 'printf 0123456789; exit 0'"); echo "rc=$? out=[$r]"
FM_BLIP_RETRY_MAX_OUTPUT_BYTES=10 FM_BLIP_RETRY_BUDGET_SECS=0 bash -c ". '$LIB'; fm_blip_retry sh -c 'echo hi; exit 7'"; echo "rc=$?"
echo "== S3 caller traps and variables untouched"
bash -c ". '$LIB'; trap 'echo caller-exit-trap-ran' EXIT; V=1; fm_blip_retry sh -c 'echo ok' >/dev/null; echo V=\$V; trap -p EXIT"
echo "== S4 SIGKILL'd caller leaks; next call sweeps dead, keeps live and old-format"
bash -c ". '$LIB'; fm_blip_retry sleep 30" & cp=$!; sleep 2; kill -KILL $cp; wait $cp 2>/dev/null; pkill -f 'sleep 30' 2>/dev/null
echo "after kill: $(ls $TMPDIR | grep fm-blip-retry)"
mkdir "$TMPDIR/fm-blip-retry.$$.LIVEZZ" "$TMPDIR/fm-blip-retry.OLDFMT"
bash -c ". '$LIB'; fm_blip_retry true"
echo "after next call: $(ls $TMPDIR | grep fm-blip-retry | tr '\n' ' ')"
echo "== S5 TERM to caller removes folder"
bash -c ". '$LIB'; fm_blip_retry sleep 30; echo SHOULD-NOT-PRINT" & cp=$!; sleep 2
sub=$(pgrep -P $cp | head -1); kill -TERM $sub; wait $cp; echo "caller rc=$?"; pkill -f 'sleep 30' 2>/dev/null
echo "dead-call folders: $(ls $TMPDIR | grep -v LIVEZZ | grep -v OLDFMT | grep -c fm-blip-retry)"
echo "== S6 Ctrl-C (INT to fg process group) stops the calling script and removes folder"
python3 - "$LIB" "$TMPDIR" <<'PY'
import os,pty,sys,time,signal,fcntl,termios,struct
lib,tmp=sys.argv[1],sys.argv[2]
pid,fd=pty.fork()
if pid==0:
    os.environ['TMPDIR']=tmp
    os.execvp('bash',['bash','--norc','-c',f". '{lib}'; x=$(fm_blip_retry sleep 30) || true; echo CALLER-CONTINUED"])
fcntl.ioctl(fd,termios.TIOCSWINSZ,struct.pack('HHHH',24,80,0,0))
time.sleep(2); os.write(fd,b'\x03')
buf=b''; end=time.time()+10
while time.time()<end:
    try: d=os.read(fd,1024)
    except OSError: break
    if not d: break
    buf+=d
_,st=os.waitpid(pid,0)
print('caller died by signal' ,os.WTERMSIG(st) if os.WIFSIGNALED(st) else None,'exit',os.WEXITSTATUS(st) if os.WIFEXITED(st) else None)
print('CALLER-CONTINUED printed:', b'CALLER-CONTINUED' in buf)
PY
pkill -f 'sleep 30' 2>/dev/null
echo "dead-call folders: $(ls $TMPDIR | grep -v LIVEZZ | grep -v OLDFMT | grep -c fm-blip-retry)"
rm -rf "$TMPDIR"
