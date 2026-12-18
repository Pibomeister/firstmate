#!/usr/bin/env bash
# PreToolUse guard that refuses a pattern kill before it runs.
#
# `pkill -f` matches its pattern against every process's full command line, so
# one broad pattern stops any lane, home, or captain whose arguments contain it.
# BSD pkill and killall also stop option parsing at the first pattern, so in
# `pkill -f 'server.js' -U 501` the `-U` and `501` become two more patterns:
# every tmux-launched Codex carries the socket path /private/tmp/tmux-501/ in
# its arguments and is killed by that command.
# This guard denies a pkill or killall invocation that passes -f, or that puts
# any option after its first pattern. It never executes, sources, evaluates, or
# expands the command; it only reads it.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-kill-pretool-check.sh [--claude]
#   bin/fm-kill-pretool-check.sh --command '<cmd>' [--claude]
#
# Stdin mode reads .tool_input.command (Claude, Codex).
#
# Exit/output contract (the shape bin/fm-cd-pretool-check.sh uses):
#   ALLOW - exit 0 and no output.
#   DENY - exit 2 and a Claude-shaped deny object on stderr. Claude requires
#          stdout to stay empty on deny; Codex blocks on exit 2 and shows stderr.
#   FAIL OPEN - empty or malformed stdin, or missing jq or python3: exit 0.
set -u

SCRIPT_DIR=$(dirname "${BASH_SOURCE[0]}")
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$SCRIPT_DIR/fm-bash-compat-lib.sh"

CMD=""
CMD_SET=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --command)
      [ "$#" -gt 1 ] || { echo "error: --command requires a value" >&2; exit 2; }
      CMD=$2; CMD_SET=1; shift 2 ;;
    --claude) shift ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ "$CMD_SET" -eq 0 ]; then
  command -v jq >/dev/null 2>&1 || exit 0
  CMD=$(jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
fi
[ -n "$CMD" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

REASON=$(python3 -I - "$CMD" <<'PY'
import os
import re
import shlex
import sys

cmd = sys.argv[1].replace("\n", ";")
try:
    lexer = shlex.shlex(cmd, posix=True, punctuation_chars=";&|()<>")
    lexer.whitespace_split = True
    tokens = list(lexer)
except ValueError:
    tokens = re.findall(r"[;&|()<>]+|[^\s;&|()<>]+", cmd)

# Options that consume the next word, so that word is not the pattern.
VALUE_OPTIONS = {
    "pkill": {"-F", "-G", "-g", "-j", "-M", "-N", "-P", "-s", "-t", "-U", "-u"},
    "killall": {"-c", "-t", "-u"},
}

for index, token in enumerate(tokens):
    name = os.path.basename(token.lstrip("`$(\"'"))
    if name not in VALUE_OPTIONS:
        continue
    pattern_seen = False
    skip = False
    for word in tokens[index + 1:]:
        if word and set(word) <= set(";&|()<>"):
            break
        if skip:
            skip = False
            continue
        if word.startswith("-") and len(word) > 1:
            if pattern_seen:
                print(f"{name} has the option {word} after its pattern, and BSD {name} reads it as another pattern")
                sys.exit(0)
            if name == "pkill" and not word.startswith("--") and "f" in word[1:]:
                print("pkill -f matches every process whose full command line contains the pattern, including other lanes and captains")
                sys.exit(0)
            skip = word in VALUE_OPTIONS[name]
            continue
        pattern_seen = True
PY
) || exit 0
[ -n "$REASON" ] || exit 0

DETAIL="[pattern-kill] $REASON; stop only a process you started, by its exact pid (kill <pid>)"
ESCAPED=$(printf '%s' "$DETAIL" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' ')
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$ESCAPED" >&2
exit 2
