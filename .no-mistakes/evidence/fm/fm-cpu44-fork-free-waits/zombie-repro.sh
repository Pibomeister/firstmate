#!/usr/bin/env bash
# zombie-repro.sh <tree> <nap|idle-nap>: EXIT-trap cleanup retires a child with fm_nap, as the host's retire_arm does.
. "$1/bin/fm-wake-lib.sh"
[ "$(type -t fm_nap_end)" = function ] || { echo "no fm_nap in this tree"; exit 0; }
sleep 300 & c=$!
clean() { trap - EXIT TERM; fm_nap_end; kill -TERM $c; i=0
  while [ $i -lt 100 ] && fm_pid_alive $c; do fm_nap 0.1; i=$((i+1)); done
  echo "${BASH_VERSION} $MODE: child seen dead after $i x 0.1s naps; state=$(ps -o stat= -p $c); SigBlk=$(awk '/SigBlk/{print $2}' /proc/$$/status)"; }
trap clean EXIT; trap 'exit 143' TERM; MODE=$2
( sleep 1; kill -TERM $$ ) &
case $2 in nap) while :; do fm_nap 0.5; done ;; child-sleep) while :; do sleep 0.5; done ;; plain-exit) sleep 1.5 & wait $! ;; esac
