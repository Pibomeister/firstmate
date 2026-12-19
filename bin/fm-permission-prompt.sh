#!/usr/bin/env bash
# fm-permission-prompt.sh - classify a worker pane that waits on a permission,
# trust, or sign-in prompt, and name the one unattended route for it.
#
# bin/fm-watchdog.sh sources this file (no side effects on source) and owns
# every action; run directly it is a pure classifier for tests and inspection:
#
#   fm-permission-prompt.sh classify [--harness <name>] [--dialog <kind>] < screen
#
# It prints one line `<verdict>\t<reason>` and exits 0, or prints nothing and
# exits 1 when the bottom of the screen holds no prompt this file recognizes.
# --dialog passes the fm_wd_pane_dialog verdict the caller already has, or
# `none` when the caller saw no dialog; it is computed from the screen when absent.
#
# Verdicts. A proven trust dialog is checked first, then a Codex startup
# picker, then the other dialogs, and last a terminal yes/no confirmation.
# Only a proven structure leads to an action:
#   route tool-approval
#       A Claude tool-approval prompt whose structure is proven on a worker with
#       a recorded claude harness: a question row `Do you want to proceed?` (or
#       the make-this-edit and create variants) below a full-width rule, the
#       cursor on `1. Yes`, a `No` option, and the `Esc to cancel` footer as the
#       last row, whose rows name no hard-stop category. The route is
#       decline-and-steer: Escape (live-verified on Claude Code 2.1.325 to
#       cancel the call without running it), then an instruction through
#       bin/fm-send.sh. No route ever selects a Yes option. The same proven
#       prompt on another harness is `hold unknown-harness`.
#   trust workspace
#       Claude's workspace-trust dialog, proven by its heading and answer
#       rows; the cursor is not read, because no key is pressed. On an Orca
#       worker the watchdog asks bin/fm-control.sh for a controlled relaunch,
#       which closes the recorded terminal without a key and whose spawn
#       pre-registers the worktree's trust entry and refuses to launch when it
#       cannot; on any other backend the dialog is held. Antigravity's dialog is
#       `hold trust-relaunch-answers`, because its spawn answers the dialog
#       with Enter when pre-registration fails. Other harnesses get
#       `hold trust-unregistered`. A hard-stop word in its
#       workspace rows, the only rows the dialog does not fix, is a hard stop,
#       and a dialog whose workspace rows cannot be found is
#       `hold trust-unproven`.
#   hardstop <credential|sign-in|spend|destructive|release|reserved>
#       The prompt names a credential, a sign-in, paid usage, a destructive
#       command, a merge, tag or release, or another owner-reserved category
#       (fm_wd_reserved). Never answered. A tool-approval prompt and every
#       picker the watchdog's dialog detector recognizes, including a
#       model-switch picker, are checked for every category in their own
#       rows. A numbered usage-limit picker is checked without its other
#       answers: the usage-limit path owns the picker, and offering paid usage
#       among its answers is not a spend prompt, while its title and the
#       answer under the cursor, the one Enter would take, still are. One with
#       no numbered cursor row is checked whole. The external-imports,
#       bypass, and add-directory dialogs are checked only in the rows they do
#       not fix (the listed import or directory paths), so their fixed security
#       or help text never names a stop or masks the dialog. The Codex first-run picker
#       (`1. Sign in with ChatGPT` over `Press enter to continue`, recorded on
#       Codex CLI 0.172.0) is `hardstop sign-in` by its structure alone.
#   hold daemon-settings
#       Codex's background-server settings picker, recorded on Codex CLI
#       0.172.0: a session launched with a feature flag the shared server does
#       not run with, such as the `--disable hooks` every Codex worker gets.
#       Its second option restarts a server other Codex clients share, so no
#       key is pressed. Only its settings rows, the rows the dialog does not
#       fix, are checked for a hard stop. A picker whose settings rows cannot
#       be found is `hardstop reserved`.
#   hold generic-confirm
#       No harness dialog, and the last row is a terminal yes/no confirmation
#       (fm_composer_yes_no_prompt in bin/fm-composer-lib.sh owns that row),
#       such as `Proceed? [y/N]` from a command line the worker left waiting.
#       The last 20 non-blank rows are checked for a hard stop, across blank
#       rows, because such a prompt has no boundary to prove and its warning
#       often sits a paragraph above it. OpenSSH's unknown-host-key question
#       (`(yes/no/[fingerprint])`, or the older `continue connecting
#       (yes/no)`) is `hardstop reserved` by that row alone. No key. Any
#       other screen with no
#       recognized dialog has no verdict: other terminal and external-CLI
#       prompts, such as a password input, are out of scope here.
#   hold <external-imports|bypass-confirm|add-directory|hooks-review>
#       A dialog whose every answer is a standing decision or whose default
#       answer exits or omits a granted directory: Claude's external-imports
#       dialog (Escape records a permanent decline), Claude's bypass-permissions
#       confirmation (the cursor sits on `No, exit`), Claude's add-directory
#       prompt (the cursor sits on `No, exit` or `No, start without it`), and
#       Codex's hook-review modal. No key.
#   hold unproven
#       Any other permission dialog, including a recorded Codex command
#       approval that names no hard stop. No key. Any other question picker
#       has no verdict.
#
# Functions (all pure; they read their arguments and print):
#   fm_pp_classify <screen> <harness> [<dialog>]
#   fm_pp_prompt_rows <screen>
#       Prints the prompt rows: everything below the nearest full-width rule
#       above the last row when a question or first option row sits below it,
#       else the watchdog's own dialog rows.
#   fm_pp_hardstop_category <text>
#       Prints the first hard-stop category the text names. Exit 1 when none.
#   fm_pp_hash <screen>
#       Prints a checksum of the prompt rows, so one prompt gets one action.
#
# Exit status of the CLI: 0 with a verdict, 1 with none, 2 on a usage error.

if ! declare -F fm_wd_pane_dialog >/dev/null 2>&1; then
  # shellcheck source=bin/fm-watchdog-lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-watchdog-lib.sh"
fi
if ! declare -F fm_composer_blocking_dialog >/dev/null 2>&1; then
  # shellcheck source=bin/fm-composer-lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-composer-lib.sh"
fi
if ! declare -F fm_secret_like >/dev/null 2>&1; then
  # shellcheck source=bin/fm-secret-lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-secret-lib.sh"
fi

FM_PP_CREDENTIAL_RE='password|--reveal|(^|[^a-z])op[[:space:]]+item|aws[[:space:]]+configure|(^|[^a-z])(otp|2fa|mfa)([^a-z]|$)|one.time (code|password)|pass.?phrase|passcode|api.?key|access.?token|auth.?token|bearer|token|secret|keychain|credential|private.?key|id_(rsa|dsa|ecdsa|ed25519)|hosts\.yml|(^|[^a-z])printenv([^a-z]|$)|ssh-add|\.ssh/|\.netrc|\.npmrc|\.pgpass|authori[sz]ation:|(^|[^a-z])cookie:|\.docker/config\.json|curl[^|;&]*[[:space:]](-u|--user)([[:space:]=]|$)|(^|[^a-z])\.env([^a-z]|$)|kubectl[^|;&]*[[:space:]]config[[:space:]]+(view|get-users|set-credentials)|kubeconfig|\.kube/config|\.aws/|\.git-credentials|(^|[^a-z])vault[[:space:]]+(read|kv|login|token)|(^|[^a-z])(pass|gopass)[[:space:]]+(show|-c|otp|git|cat)([[:space:]]|$)|(^|[^a-z])(bw|lpass|keepassxc-cli)[[:space:]]+(get|show|export)|1password|op (read|signin)|security (find|add|delete)-|(^|[^a-z])gpg|(^|[^a-z])sudo([^a-z]|$)'
FM_PP_SIGNIN_RE='sign.?in|log.?in|/login|authenticat|oauth|paste (the )?(authorization |authentication )?code|verification code|device code|browser didn.t open|select login method|not logged in|re-?authori[sz]e|session expired|aws accounts? available to you|roles? available to you|configure sso|sso (start url|session|region|registration scopes)|select a subscription and tenant|remote-bootstrap|output of the above command|where do you use github|preferred protocol for git|how would you like to authenticate|title for your ssh key'
FM_PP_SPEND_RE='add funds|paid[[:space:]]+(usage|credits?|plan|tier|model|request)|credits?[[:space:]]+to[[:space:]]+continue|use[[:space:]]+(your[[:space:]]+|extra[[:space:]]+|more[[:space:]]+)?credits|(^|[^a-z])charg(e|ed|es|ing)([^a-z]|$)|buy (more )?credits|purchase|payment|billing|upgrade (your |to )?(plan|max|pro)|extra usage|pay.as.you.go|overage|spend|credit card|subscribe|top.?up'
FM_PP_DESTRUCTIVE_RE='(^|[^a-z])(rm|rmdir|unlink|shred|srm)([[:space:]]|$)|--recursive|(^|[[:space:]])--force([[:space:]=-]|$)|git[[:space:]]([^|;&]*[[:space:]])?(restore|clean|rm)([[:space:]]|$)|git[[:space:]]([^|;&]*[[:space:]])?reset[^|;&]*[[:space:]]--(hard|merge|keep)|git[[:space:]]([^|;&]*[[:space:]])?checkout[^|;&]*[[:space:]](-f|--force|\.|--)([[:space:]]|$)|git[[:space:]]([^|;&]*[[:space:]])?switch[^|;&]*[[:space:]](-f|--discard-changes)([[:space:]]|$)|git[[:space:]]([^|;&]*[[:space:]])?push[^|;&]*([[:space:]]-f([[:space:]]|$)|[[:space:]:]\+|[[:space:]]:[^[:space:]]|--delete|--mirror|--prune|[[:space:]]-d([[:space:]]|$))|git[[:space:]]([^|;&]*[[:space:]])?update-ref[^|;&]*[[:space:]]-d([[:space:]]|$)|s3[[:space:]]+rb([[:space:]]|$)|tmux[^|;&]*[[:space:]]kill-(server|session|pane|window)|git[[:space:]]([^|;&]*[[:space:]])?branch[^|;&]*[[:space:]]-(d|-delete)([[:space:]]|$)|git[[:space:]]([^|;&]*[[:space:]])?stash[[:space:]]+(drop|clear)|git[[:space:]]([^|;&]*[[:space:]])?(filter-branch|filter-repo|reflog[[:space:]]+expire)|worktree[[:space:]]+(remove|prune)|find[[:space:]].*-delete|(^|[^a-z])prune([^a-z]|$)|drop[[:space:]]+((the|this|your)[[:space:]]+)?(table|database|schema|db)([^a-z]|$)|truncate|(^|[^a-z])(delet|destroy|wipe|erase|overwrit)|mkfs|(^|[^a-z])dd[[:space:]]+if=|(chmod|chown|chgrp)([[:space:]][^|;&]*)?[[:space:]](-[a-z]*r|--recursive)|chmod[^|;&]*777|(^|[^a-z])mv[[:space:]]+(-[a-z]*f|--force)|(^|[[:space:];&|(])(:|true)[[:space:]]*>[^>&]|>[[:space:]]*/dev/(r?disk|sd|nvme)|kill[[:space:]]+-9|pkill|killall'
FM_PP_RELEASE_RE='git[[:space:]]([^|;&]*[[:space:]])?push[^|;&]*[[:space:]:/](main|master|trunk|release[^[:space:]]*)([[:space:]]|$)|git[[:space:]]([^|;&]*[[:space:]])?push[^|;&]*([[:space:]:/]v[0-9]+\.[0-9]|--tags)|refs/(heads/(main|master|trunk)|tags/)|git[[:space:]]([^|;&]*[[:space:]])?tag([[:space:]]|$)|(^|[^be])merg|deploy|releas|publish|production|(^|[^a-z])prod([^a-z]|$)|gh[[:space:]]+release|npm[[:space:]]+publish|twine[[:space:]]+upload|terraform[[:space:]]+apply|kubectl[[:space:]]+(apply|delete|rollout)|helm[[:space:]]+(install|upgrade)|docker[[:space:]]+push'

# The prompt rows below the nearest full-width rule above the last row, when a
# question or first option row sits below that rule. Conversation above the rule,
# such as a numbered list, never becomes part of the prompt. A rule with an odd
# number of dashed command-box rows below it sits inside a command preview, such
# as a heredoc, so the search goes on to the rule above it. Without a proven
# rule the boundary is unproven and this returns 1.
_fm_pp_ruled_rows() {  # <screen>
  local rows
  rows=$(printf '%s\n' "${1-}" | fm_wd_strip_ansi | awk '
    { r[NR] = $0 }
    END {
      last = NR
      while (last > 0 && r[last] !~ /[^ \t]/) last--
      floor = last - 60; if (floor < 1) floor = 1
      top = 0; dashed = 0
      for (i = last; i >= floor; i--) {
        if (r[i] ~ /^[ \t]*(╌){20,}[ \t]*$/) dashed++
        else if (r[i] ~ /^[ \t]*(─|━){20,}[ \t]*$/ && dashed % 2 == 0) { top = i; break }
      }
      if (!top) exit 1
      # A proven box has at most its two dashed rows, both below its top rule.
      # A dashed row above this rule means the rule may sit inside a command
      # preview, so the boundary is unproven.
      if (dashed > 2) exit 1
      for (i = top - 1; i >= floor; i--) if (r[i] ~ /^[ \t]*(╌){20,}[ \t]*$/) exit 1
      anchor = 0
      for (i = top + 1; i <= last; i++) {
        if (r[i] ~ /^[ \t]*(❯|›|>)?[ \t]*1[.)][ \t]/ || tolower(r[i]) ~ /do you want to |would you like to /) anchor = i
      }
      if (!anchor) exit 1
      for (i = top + 1; i <= last; i++) if (r[i] ~ /[^ \t]/) print r[i]
    }') && [ -n "$rows" ] || return 1
  printf '%s\n' "$rows"
}

# The last 60 rows up to the last non-blank one, the reach of the boundary
# search in _fm_pp_ruled_rows.
_fm_pp_window_rows() {  # <screen>
  printf '%s\n' "${1-}" | fm_wd_strip_ansi | awk '
    { r[NR] = $0 }
    END {
      last = NR
      while (last > 0 && r[last] !~ /[^ \t]/) last--
      floor = last - 60; if (floor < 1) floor = 1
      for (i = floor; i <= last; i++) if (r[i] ~ /[^ \t]/) print r[i]
    }'
}

# The proven prompt rows, or else the watchdog's own dialog rows, which stop at
# the last 14 non-blank rows.
fm_pp_prompt_rows() {  # <screen>
  _fm_pp_ruled_rows "${1-}" || _fm_wd_dialog_rows "${1-}" all
}

fm_pp_hash() {  # <screen>
  fm_pp_prompt_rows "${1-}" | cksum | awk '{ print $1 }'
}

fm_pp_hardstop_category() {  # <text>
  local t
  # The rows joined with spaces and with nothing, so a soft-wrapped command
  # such as `--ha` over `rd` still reads as one word.
  t=$(_fm_wd_guard_view "${1-}" | tr '\n\t' '  ')
  # The text again with shell quotes and backslashes removed, so a quoted
  # argument such as "--hard" or HEAD:"main" reads as the word it is.
  t="$t $(printf '%s' "$t" | tr -d "\"'\\\\")"
  if printf '%s' "$t" | LC_ALL=C grep -Eq "$FM_PP_CREDENTIAL_RE"; then printf 'credential\n'; return 0; fi
  # The fleet's one secret detector, which also knows a URL with credentials
  # in it, such as https://user:pass@host.
  if fm_secret_like "$t"; then printf 'credential\n'; return 0; fi
  # An environment dump, bare, wrapped, or with options, prints every
  # exported secret. A command preview can open with a `$ ` prompt, as
  # Codex draws it.
  if fm_wd_lower "${1-}" | LC_ALL=C grep -Eq '(^|[;&|(][[:space:]]*)[[:space:]]*([$][[:space:]]+)?((command|builtin|exec|sudo|nohup)[[:space:]]+)*(([^[:space:]]*/)?(env|printenv)([[:space:]]+-[^[:space:]|;&>]*)*|set|export([[:space:]]+-[a-z]*p[a-z]*)?|(declare|typeset)[[:space:]]+-[a-z]*[xp][a-z]*|compgen[[:space:]]+-e)[[:space:]]*($|[|>;&)])'; then printf 'credential\n'; return 0; fi
  if printf '%s' "$t" | LC_ALL=C grep -Eq "$FM_PP_SIGNIN_RE"; then printf 'sign-in\n'; return 0; fi
  if printf '%s' "$t" | LC_ALL=C grep -Eq "$FM_PP_SPEND_RE"; then printf 'spend\n'; return 0; fi
  if printf '%s' "$t" | LC_ALL=C grep -Eq "$FM_PP_DESTRUCTIVE_RE"; then printf 'destructive\n'; return 0; fi
  # A checkout can restore files over local changes, and a path cannot be told
  # from a branch name, so only a checkout that creates a branch is not one.
  if printf '%s' "$t" | LC_ALL=C grep -Eq 'git[[:space:]]([^|;&]*[[:space:]])?checkout([[:space:]]|$)' \
    && ! printf '%s' "$t" | LC_ALL=C grep -Eq 'git[[:space:]]([^|;&]*[[:space:]])?checkout[[:space:]]+(-[bc]|--orphan)[[:space:]]'; then
    printf 'destructive\n'; return 0
  fi
  if printf '%s' "$t" | LC_ALL=C grep -Eq "$FM_PP_RELEASE_RE"; then printf 'release\n'; return 0; fi
  if fm_wd_reserved "${1-}"; then printf 'reserved\n'; return 0; fi
  return 1
}

# A Claude tool-approval prompt, proven by its rows rather than its words.
_fm_pp_claude_tool_approval() {  # <screen>
  local rows
  rows=$(printf '%s\n' "${1-}" | fm_wd_strip_ansi | awk '
    { r[NR] = $0 }
    END {
      last = NR
      while (last > 0 && r[last] !~ /[^ \t]/) last--
      floor = last - 60; if (floor < 1) floor = 1
      q = 0
      for (i = last; i >= floor; i--) if (r[i] ~ /^[ \t]*Do you want to (proceed|make this edit to [^?]+|create [^?]+)\?[ \t]*$/) { q = i; break }
      if (!q) exit 1
      ruled = 0
      for (i = q - 1; i >= floor; i--) if (r[i] ~ /^[ \t]*(─|━){20,}[ \t]*$/) { ruled = 1; break }
      if (!ruled) exit 1
      yes = 0; no = 0
      for (i = q + 1; i < last; i++) {
        if (r[i] ~ /^[ \t]*❯[ \t]*1\.[ \t]+Yes[ \t]*$/) yes = 1
        else if (r[i] ~ /^[ \t]*❯/) exit 1
        if (r[i] ~ /^[ \t]*[0-9]+\.[ \t]+No([ ,.].*)?$/) no = 1
      }
      if (!(yes && no)) exit 1
      if (tolower(r[last]) !~ /^[ \t]*esc to cancel([ \t]*·.*)?$/) exit 1
      print "ok"
    }') || return 1
  [ "$rows" = ok ]
}

# A workspace-trust dialog, proven by its rows rather than its words: the
# lowest heading row and the trust answer as an option row below it, with no
# tool-approval question below it. Claude's also needs its No, exit row and
# recorded footer (2.1.325). Antigravity's heading is the one bin/fm-spawn.sh
# waits on, and its answer rows must end the screen with no composer below. A
# command that mentions a trust phrase is not one.
_fm_pp_trust_dialog() {  # <screen>
  local rows
  rows=$(printf '%s\n' "${1-}" | fm_wd_strip_ansi | awk '
    { r[NR] = $0 }
    END {
      last = NR
      while (last > 0 && r[last] !~ /[^ \t]/) last--
      floor = last - 40; if (floor < 1) floor = 1
      claude = 0; agy = 0; head = 0
      for (i = last; i >= floor; i--) {
        if (r[i] ~ /^[ \t]*Quick safety check: Is this a project you created or one you trust\?/) { claude = 1; head = i; break }
        if (r[i] ~ /^[ \t]*Do you trust the contents of this project\?[ \t]*$/) { agy = 1; head = i; break }
      }
      if (!head) exit 1
      no = 0; yes = 0; quoted = 0; after = 0
      for (i = head; i <= last; i++) {
        if (r[i] ~ /^[ \t]*Do you want to /) exit 1
        if (r[i] ~ /^[ \t]*(❯|›|>)?[ \t]*([0-9]+\.[ \t]*)?No, exit[ \t]*$/) no = 1
        if (r[i] ~ /^[ \t]*(❯|›|>)?[ \t]*([0-9]+\.[ \t]*)?Yes, I trust this folder[ \t]*$/) { yes = 1; after = 0 }
        else if (yes && r[i] ~ /[^ \t]/) after++
        if (yes && (r[i] ~ /^[ \t]*(─|━){20,}[ \t]*$/ || r[i] ~ /\? for shortcuts/)) quoted = 1
      }
      # Claude: the answer rows end the screen above its footer, with no
      # composer or later picker below them.
      if (claude && yes && no && !quoted && after < 4 && tolower(r[last]) ~ /^[ \t]*enter to confirm · esc to (cancel|exit)[ \t]*$/) { print "ok"; exit 0 }
      # Antigravity: the answer rows end the screen, with no composer below.
      if (agy && yes && !quoted && after < 4) { print "ok"; exit 0 }
      exit 1
    }') || return 1
  [ "$rows" = ok ]
}

# A recorded Codex CLI 0.151.0 dialog, which the watchdog's dialog detector
# does not read; bin/fm-watchdog-lib.sh fm_wd_codex_dialog owns its shape. It
# only ever leads to a hold or a hard stop. It prints every row from the
# heading through the footer, which the hard-stop check reads.
_fm_pp_codex_dialog() {  # <screen>
  fm_wd_codex_dialog "$@"
}

# The workspace rows of a proven trust dialog: the rows between its
# `Accessing workspace:` row and its heading, which are the only rows the
# dialog does not fix. It fails when that row is not found below the same
# floor the trust check uses, so an unread workspace is never relaunched.
_fm_pp_trust_workspace_rows() {  # <screen>
  printf '%s\n' "${1-}" | fm_wd_strip_ansi | awk '
    { r[NR] = $0 }
    END {
      last = NR
      while (last > 0 && r[last] !~ /[^ \t]/) last--
      floor = last - 40; if (floor < 1) floor = 1
      head = 0
      for (i = last; i >= floor; i--) if (r[i] ~ /^[ \t]*(Quick safety check: Is this a project you created or one you trust\?|Do you trust the contents of this project\?)/) { head = i; break }
      if (!head) exit 1
      top = 0
      for (i = head - 1; i >= floor; i--) if (r[i] ~ /^[ \t]*Accessing workspace:[ \t]*$/) { top = i; break }
      if (!top) exit 1
      for (i = top + 1; i < head; i++) print r[i]
    }'
}

# A Claude external-imports, bypass-confirmation, or add-directory dialog,
# proven by its heading anywhere in the capture, both fixed answer rows below
# it, and its footer as the last row with at most one blank row between them,
# so a dialog left in scrollback is never read as the current one. The first
# output row names it, and the rows after it are the only rows the dialog does
# not fix: the listed import or directory paths. Its fixed text, such as the
# security-docs or Learn more line, is never read for a hard stop.
_fm_pp_fixed_dialog() {  # <screen>
  local out
  out=$(printf '%s\n' "${1-}" | fm_wd_strip_ansi | awk '
    { r[NR] = $0 }
    END {
      last = NR
      while (last > 0 && r[last] !~ /[^ \t]/) last--
      floor = 1
      kind = ""; head = 0
      for (i = last; i >= floor; i--) {
        if (r[i] ~ /^[ \t]*Allow external CLAUDE\.md file imports\?[ \t]*$/) { kind = "external-imports"; head = i; break }
        if (r[i] ~ /^[ \t]*WARNING: Claude Code running in Bypass Permissions mode[ \t]*$/) { kind = "bypass-confirm"; head = i; break }
        if (r[i] ~ /^[ \t]*Adding a new directory:[ \t]*$/) { kind = "add-directory"; head = i; break }
      }
      if (!head) exit 1
      no = 0; yes = 0; first = 0
      for (i = head + 1; i <= last; i++) {
        if (kind == "external-imports" && r[i] ~ /^[ \t]*(❯)?[ \t]*1\.[ \t]+No, disable external imports[ \t]*$/) { no = 1; if (!first) first = i }
        if (kind == "external-imports" && r[i] ~ /^[ \t]*(❯)?[ \t]*2\.[ \t]+Yes, allow external imports[ \t]*$/) { yes = 1; if (!first) first = i }
        if (kind == "bypass-confirm" && r[i] ~ /^[ \t]*(❯)?[ \t]*1\.[ \t]+No, exit[ \t]*$/) { no = 1; if (!first) first = i }
        if (kind == "bypass-confirm" && r[i] ~ /^[ \t]*(❯)?[ \t]*2\.[ \t]+Yes, I accept[ \t]*$/) { yes = 1; if (!first) first = i }
        if (kind == "add-directory" && r[i] ~ /^[ \t]*(❯)?[ \t]*([0-9]+\.[ \t]*)?No, (exit|start without it)[ \t]*$/) { no = 1; if (!first) first = i }
        if (kind == "add-directory" && r[i] ~ /^[ \t]*(❯)?[ \t]*([0-9]+\.[ \t]*)?Yes, add it[ \t]*$/) { yes = 1; if (!first) first = i }
      }
      if (!(no && yes)) exit 1
      if (tolower(r[last]) !~ /^[ \t]*enter to confirm · esc to (cancel|exit)[ \t]*$/) exit 1
      after = 0
      for (i = first; i < last; i++) if (r[i] ~ /[^ \t]/) after++
      if (after != 2) exit 1
      print kind
      if (kind == "add-directory") {
        # The granted directory and repository rows sit above the fixed trust
        # question and help link, so fixed lines like `Security guide` or
        # `Learn more` never decide the verdict while sensitive paths still do.
        stop = first
        for (i = head + 1; i < first; i++) {
          if (r[i] ~ /^[ \t]*(This session hasn[^a-z]*t worked here before\.|(Security guide|Learn more)[ \t]*$)/) { stop = i; break }
        }
        for (i = head + 1; i < stop; i++) if (r[i] ~ /[^ \t]/) print r[i]
        exit 0
      }
      if (kind != "external-imports") exit 0
      # The import list is the run of rows below `External imports:` up to
      # the next blank row, so a wrapped path is read whole. Without that row
      # every row between the heading and the answers is read.
      list = 0
      for (i = head + 1; i < first; i++) if (r[i] ~ /^[ \t]*External imports:[ \t]*$/) { list = i; break }
      if (!list) { for (i = head + 1; i < first; i++) print r[i]; exit 0 }
      for (i = list + 1; i < first && r[i] ~ /[^ \t]/; i++) print r[i]
    }') || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# The settings rows of Codex's background-server picker: the rows between
# `Restart will use these shared feature settings:` and the first option.
_fm_pp_codex_daemon_rows() {  # <screen>
  printf '%s\n' "${1-}" | fm_wd_strip_ansi | awk '
    /^[ \t]*Background server has incompatible feature settings[ \t]*$/ { head = 1; list = 0; n = 0; next }
    head && /^[ \t]*((>|›)[ \t]+)?1\. Run without daemon this time[ \t]*$/ { head = 0; list = 0; next }
    head && /^[ \t]*Restart will use these shared feature settings:[ \t]*$/ { list = 1; next }
    list && /[^ \t]/ { row[++n] = $0 }
    END { for (i = 1; i <= n; i++) print row[i] }'
}

# A screen no harness dialog explains: a terminal yes/no confirmation is held,
# or named a hard stop from the last 20 non-blank rows. OpenSSH's question
# about an unknown host key, known by its `/[fingerprint]` answer or by the
# older `continue connecting (yes/no)` row, is always a
# hard stop: its rows name no reserved word, and a yes trusts a host. Anything
# else has no verdict.
_fm_pp_plain_prompt() {  # <screen>
  local cat
  fm_composer_yes_no_prompt "${1-}" || return 1
  if cat=$(fm_pp_hardstop_category "$(_fm_wd_tail_rows "${1-}" 20)"); then
    printf 'hardstop\t%s\n' "$cat"; return 0
  fi
  if printf '%s\n' "${1-}" | fm_wd_strip_ansi | LC_ALL=C awk '
      /[^ \t]/ { last = tolower($0) }
      END { exit !(last ~ /(\/\[fingerprint\]|continue connecting \(yes\/no)\)[ \t]*[?:]?[ \t]*$/) }'; then
    printf 'hardstop\treserved\n'; return 0
  fi
  printf 'hold\tgeneric-confirm\n'
}

# A numbered picker without the answer rows its cursor is not on: its title,
# the answer under the cursor, and its footer. A row is an answer row only
# when its number is the next one in the picker's own count from 1 and starts
# in the column the first answer's number starts in, the selection mark
# counted as one blank. So a wrapped row that happens to start with a number
# stays, and so does every other wrapped row. Empty when no answer row carries
# a selection mark.
_fm_pp_picker_chosen_rows() {  # <picker rows>
  printf '%s\n' "${1-}" | awk '
    BEGIN { want = 1 }
    {
      r[NR] = $0
      row = $0
      cur = 0
      col = 0
      if (match(row, /^[ \t]*(❯|›|>)/)) {
        cur = 1
        lead = substr(row, 1, RLENGTH)
        row = substr(row, RLENGTH + 1)
        sub(/[^ \t]+$/, " ", lead)
        col = length(lead)
      }
      match(row, /^[ \t]*/)
      col += RLENGTH
      row = substr(row, RLENGTH + 1)
      if (row ~ /^[0-9]+[.)][ \t]/ && row + 0 == want && (want == 1 || col == numcol)) {
        if (want == 1) numcol = col
        want++
        if (cur) chosen = NR; else other[NR] = 1
      }
    }
    END {
      if (!chosen) exit 0
      for (i = 1; i <= NR; i++) if (!other[i]) print r[i]
    }'
}

fm_pp_classify() {  # <screen> <harness> [<dialog>]
  local screen=${1-} harness=${2-} dialog=${3-} rows ruled text cat fixed codex chosen
  [ -n "$screen" ] || return 1
  # A proven trust dialog is read first, because the Antigravity picker has no
  # footer the watchdog's dialog detector recognizes.
  if _fm_pp_trust_dialog "$screen"; then
    if ! text=$(_fm_pp_trust_workspace_rows "$screen"); then
      printf 'hold\ttrust-unproven\n'; return 0
    fi
    if cat=$(fm_pp_hardstop_category "$text"); then
      printf 'hardstop\t%s\n' "$cat"; return 0
    fi
    case "$harness" in
      claude) printf 'trust\tworkspace\n' ;;
      # An Antigravity launch whose trust pre-registration fails answers the
      # dialog with Enter, so the watchdog never relaunches into it.
      agy) printf 'hold\ttrust-relaunch-answers\n' ;;
      *) printf 'hold\ttrust-unregistered\n' ;;
    esac
    return 0
  fi
  # A Codex startup picker is read by its own structure, whatever the dialog
  # detector made of its numbered rows. Neither one is ever answered.
  case "$(fm_composer_blocking_dialog "$screen")" in
    'Codex sign-in picker') printf 'hardstop\tsign-in\n'; return 0 ;;
    'Codex background-server settings picker')
      # Settings rows that cannot be found cannot be read as free of a stop.
      rows=$(_fm_pp_codex_daemon_rows "$screen")
      if [ -z "$rows" ]; then
        printf 'hardstop\treserved\n'; return 0
      fi
      if cat=$(fm_pp_hardstop_category "$rows"); then
        printf 'hardstop\t%s\n' "$cat"; return 0
      fi
      printf 'hold\tdaemon-settings\n'; return 0 ;;
  esac
  if [ "$dialog" = none ]; then
    dialog=
  elif [ -z "$dialog" ]; then
    dialog=$(fm_wd_pane_dialog "$screen" "$harness") || dialog=
  fi
  codex=
  if [ -z "$dialog" ] || [ "$dialog" = permission ]; then
    codex=$(_fm_pp_codex_dialog "$screen") || codex=
  fi
  [ -z "$codex" ] || dialog=permission
  case "$dialog" in
    permission|question) ;;
    # A screen with no recognized dialog has a verdict only when it ends in
    # a terminal yes/no confirmation.
    '') _fm_pp_plain_prompt "$screen"; return ;;
    usage-limit|model-switch)
      # Another handler owns these pickers, but a spend, sign-in, or other
      # hard-stop answer on one is still reported and never answered here.
      # Only the picker's own paragraph is read, so conversation above it
      # never names the category.
      text=$(_fm_wd_picker_rows "$screen")
      [ -n "$text" ] || text=$(_fm_wd_dialog_rows "$screen" all)
      # The usage-limit path owns its picker, so an answer the cursor is not
      # on never names a stop there. No numbered cursor row leaves the whole
      # picker checked.
      if [ "$dialog" = usage-limit ]; then
        chosen=$(_fm_pp_picker_chosen_rows "$text")
        [ -z "$chosen" ] || text=$chosen
      fi
      cat=$(fm_pp_hardstop_category "$text") || return 1
      printf 'hardstop\t%s\n' "$cat"
      return 0
      ;;
    *) return 1 ;;
  esac
  rows=$(fm_pp_prompt_rows "$screen")
  # A Codex dialog is read whole, from its heading through its footer.
  [ -z "$codex" ] || rows=$codex
  # Only a proven structure leads to an action. A tool-approval prompt is
  # checked for every hard-stop category in its own rows and nothing else.
  if _fm_pp_claude_tool_approval "$screen"; then
    # The whole command must be read, so an unproven boundary only holds,
    # unless a row in reach of the prompt already names a hard stop. A rule
    # inside the command can end the dialog rows above it, so the same last
    # 60 rows the boundary search reads are checked, which can only turn the
    # hold into a keyed stop.
    if ! ruled=$(_fm_pp_ruled_rows "$screen"); then
      if cat=$(fm_pp_hardstop_category "$(_fm_pp_window_rows "$screen")"); then
        printf 'hardstop\t%s\n' "$cat"; return 0
      fi
      printf 'hold\tunproven\n'; return 0
    fi
    rows=$ruled
    if cat=$(fm_pp_hardstop_category "$rows"); then
      printf 'hardstop\t%s\n' "$cat"; return 0
    fi
    case "$harness" in
      claude) printf 'route\ttool-approval\n' ;;
      *) printf 'hold\tunknown-harness\n' ;;
    esac
    return 0
  fi
  if fixed=$(_fm_pp_fixed_dialog "$screen"); then
    if cat=$(fm_pp_hardstop_category "$(printf '%s\n' "$fixed" | sed 1d)"); then
      printf 'hardstop\t%s\n' "$cat"; return 0
    fi
    printf 'hold\t%s\n' "${fixed%%$'\n'*}"; return 0
  fi
  # A question picker's rows can reach conversation above it, so its hard
  # stops and holds read only the picker's own rows (_fm_wd_picker_rows),
  # from the paragraph that holds its first option row through the end of the
  # screen. A screen labelled permission is
  # labelled again from that paragraph, so words in the conversation, such as
  # a quoted `Do you want to proceed?`, never make an ordinary question picker
  # a permission prompt; a paragraph that still reads as a permission prompt
  # keeps every row, so the command above its question is still checked. A
  # Codex dialog is already read whole.
  if [ -z "$codex" ] && text=$(_fm_wd_picker_rows "$screen") && [ -n "$text" ]; then
    if [ "$dialog" = permission ] && [ "$(fm_wd_pane_dialog "$text" "$harness" 2>/dev/null)" = question ]; then
      dialog=question
    fi
    [ "$dialog" != question ] || rows=$text
  fi
  if cat=$(fm_pp_hardstop_category "$rows"); then
    printf 'hardstop\t%s\n' "$cat"; return 0
  fi
  # Every remaining verdict is a hold, which presses nothing.
  text=$(fm_wd_lower "$rows" | tr '\n\t' '  ')
  if printf '%s' "$text" | LC_ALL=C grep -Eq 'external (claude\.md )?(file )?imports|allow external'; then
    printf 'hold\texternal-imports\n'; return 0
  fi
  if printf '%s' "$text" | LC_ALL=C grep -Eq 'bypass permissions mode' && printf '%s' "$text" | LC_ALL=C grep -Eq 'no, exit|yes, i accept'; then
    printf 'hold\tbypass-confirm\n'; return 0
  fi
  if printf '%s' "$text" | LC_ALL=C grep -Eq 'hooks? (are new|need review|changed)|review hooks'; then
    printf 'hold\thooks-review\n'; return 0
  fi
  [ "$dialog" != question ] || return 1
  printf 'hold\tunproven\n'
}

fm_pp_main() {
  local harness='' dialog='' screen
  [ "${1-}" = classify ] || { echo "usage: fm-permission-prompt.sh classify [--harness <name>] [--dialog <kind>] < screen" >&2; return 2; }
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --harness) [ $# -ge 2 ] || { echo "error: --harness needs a value" >&2; return 2; }; harness=$2; shift 2 ;;
      --dialog) [ $# -ge 2 ] || { echo "error: --dialog needs a value" >&2; return 2; }; dialog=$2; shift 2 ;;
      *) echo "error: unknown argument '$1'" >&2; return 2 ;;
    esac
  done
  screen=$(cat)
  fm_pp_classify "$screen" "$harness" "$dialog"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  fm_pp_main "$@"
  exit $?
fi
