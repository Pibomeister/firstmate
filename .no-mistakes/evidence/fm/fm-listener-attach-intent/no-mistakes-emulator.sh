#!/usr/bin/env bash
# Emulator of the external no-mistakes CLI. State lives in $(git cwd)/../nm.
# Refusal and elapsed-wait lines are the literal strings of the v1.106.1 binary.
S=$(cd .. && pwd)/nm
printf '%s %s\n' "$(date +%T)" "$*" >> "$S/calls"
case "$*" in
  'axi run --wait 24h')
    while :; do
      if [ -e "$S/elapse" ]; then rm "$S/elapse"; printf 'error: wait of 24h0m0s elapsed while driving the run\nhelp[1]: "not a pipeline failure"\n'; exit 1; fi
      if [ -e "$S/fail" ]; then cat "$S/fail"; exit 1; fi
      # bare reattach is refused unless HEAD equals the run head
      if [ "$(git rev-parse HEAD)" != "$(cat "$S/runhead")" ] || [ -e "$S/norun" ]; then
        printf 'error: "--intent or --intent-file is required to start a run"\nhelp[1]: "Pass --intent"\n'; exit 2; fi
      if [ -e "$S/drive" ]; then cat "$S/drive"; exit 0; fi
      read -t 1 <> <(:) || true
    done ;;
  'axi status') [ ! -e "$S/status-fail" ] || { echo 'error: io'; exit 1; }; cat "$S/status" ;;
  'axi logs --step ci --run RUN1 --full') cat "$S/ci-log" ;;
  'daemon status') [ ! -e "$S/daemon-hang" ] || exec sleep 45; cat "$S/daemon" ;;
  *) echo "unexpected: $*" >&2; exit 90 ;;
esac
