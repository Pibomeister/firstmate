#!/usr/bin/env bash
set -u
cd "$RUN_ROOT"
. bin/fm-backend.sh
fm_backend_source herdr
fm_backend_herdr_cli() {
 local s=$1; shift
 if [ "${SLOW_READ:-0}" = 1 ] && [ "$1 ${2:-}" = 'pane read' ]; then
   case " $* " in *' --source recent '*) sleep 24 ;; esac
 fi
 bin/fm-herdr-lab.sh run "$s" "$@"
}
BACKEND=herdr; W=; T="$LAB_SESSION:$LAB_PANE"
kimi_capture() {
  fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}
kimi_composer_is_empty() {
  [ "$(fm_backend_composer_state "$BACKEND" "$T" "$W" 2>/dev/null)" = empty ]
}
kimi_pane_echoes_pointer() { # <plain-pane-capture>
  local line echoed=0 echo_re ctx_re=${FM_COMPOSER_KIMI_CONTEXT_RE:-${FM_COMPOSER_KIMI_CONTEXT_RE_DEFAULT:-}}
  echo_re='^[[:space:]]*(✨|✦|❯)[[:space:]]+Read the brief at'
  [ -n "$ctx_re" ] || return 1
  while IFS= read -r line; do
    if [[ $line =~ $echo_re ]]; then
      echoed=1
    elif [ "$echoed" -eq 1 ] && [[ $line =~ $ctx_re ]]; then
      return 0
    fi
  done <<EOF
$1
EOF
  return 1
}
kimi_delivery_is_confirmed() { # <plain-pane-capture>
  local pane=$1
  kimi_composer_is_empty || return 1
  if kimi_pane_echoes_pointer "$pane" ||
    printf '%s\n' "$pane" |
    grep -qiE 'context:[[:space:]]*(0\.[0-9]*[1-9][0-9]*|[1-9][0-9]*([.][0-9]+)?)[[:space:]]*%'; then
    return 0
  fi
  return 1
}
kimi_wait_for_delivery() {
  local pane i=0 max=${FM_KIMI_DELIVERY_POLLS:-40} interval=${FM_KIMI_POLL_INTERVAL:-0.5}
  # Capture and composer classification spend the same 20-second acceptance
  # window as polling sleeps. A slow backend must never confirm late evidence.
  local deadline=$((SECONDS + 20))
  while [ "$i" -lt "$max" ] && [ "$SECONDS" -lt "$deadline" ]; do
    pane=$(kimi_capture)
    [ "$SECONDS" -lt "$deadline" ] || return 1
    if kimi_delivery_is_confirmed "$pane" && [ "$SECONDS" -lt "$deadline" ]; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || [ "$SECONDS" -ge "$deadline" ] || sleep "$interval"
  done
  return 1
}
case "$1" in
 state) fm_backend_composer_state "$BACKEND" "$T" "$W" ;;
 confirm) pane=$(kimi_capture); kimi_delivery_is_confirmed "$pane" ;;
 submit) fm_backend_send_text_submit "$BACKEND" "$T" "$POINTER" 3 0.5 0 "$W" ;;
 wait) kimi_wait_for_delivery ;;
esac
