case "$0" in
  */bin/fm-handoff-ack.sh)
    {
      printf 'ack_entry pid=%s parent=%s term_program=%s handle=%s thread=%s session=%s\n' "$$" "$PPID" "${TERM_PROGRAM:-}" "${ORCA_TERMINAL_HANDLE:-}" "${CODEX_THREAD_ID:-}" "${CODEX_SESSION_ID:-}"
      p=$$
      for hop in 1 2 3 4 5 6 7 8 9 10; do
        ps -p "$p" -o pid=,ppid=,comm=
        p=$(ps -p "$p" -o ppid= | tr -d ' ')
        [ "${p:-0}" -gt 1 ] || break
      done
    } >> ~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY/real-ack-environment.txt 2>&1
    ;;
esac
