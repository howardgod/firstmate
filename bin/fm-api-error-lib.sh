#!/usr/bin/env bash
# fm-api-error-lib.sh - a worker whose turn a harness API error stopped is
# nudged to continue instead of sitting idle.
#
# ONE owner of: which rendered harness output means "the last turn ended on a
# retryable model-API error", the fixed continue message, the attempt
# schedule, and the durable per-task attempt ledger. bin/fm-watch.sh owns the
# cadence (it consults this library only for an idle, stable pane, before its
# afk, terminal, and declared-wait branches) and the wake; the steering inbox
# (bin/fm-task-inbox-lib.sh) owns the record and the doorbell.
#
# The rule:
#   - A stopped worker is one whose pane is idle and unchanged across polls
#     and whose LAST output is a retryable API error. A `paused:` or other
#     declared wait does not change that verdict: the harness, not the worker,
#     ended the turn.
#   - Such a worker gets the fixed continue message through the ordinary
#     steering inbox, at most FM_API_ERROR_NUDGE_DELAYS attempts (default three:
#     1, 5, and 15 minutes after the stop was first seen or the previous
#     attempt). The record is written fire-and-forget so the inbox re-ring
#     ladder does not race this schedule; every attempt of one episode rings
#     that same record.
#   - Still stopped at least FM_API_ERROR_NUDGE_SETTLE_SECS (default 60) after
#     the last attempt, it wakes firstmate once with a reason naming the error.
#   - The ledger resets when the worker produces new output: it acknowledges
#     the continue record (moves it into handled/), or an idle stable pane no
#     longer ends on such an error. A busy pane changes nothing.
#   - Never interrupts, relaunches, or otherwise drives worker lifecycle, and
#     never steers a pane whose last output is not such an error.
#
# Harness coverage: only Claude Code's rendering is known and verified
# (docs/verification/runtime-backends.md "Claude API-error stop"). Two
# independent signals, either of which carries the verdict:
#   1. the last transcript block above the composer holds an `API Error:` line
#      whose text is a retryable class (5xx, 529 or Overloaded, 429 or rate
#      limit, a connection or timeout failure);
#   2. the composer's placeholder reads `Resend your message to try again`,
#      which Claude Code shows only after a retryable failure (a 400 or 401
#      shows a different placeholder).
# Another harness gets a branch in fm_api_error_stop_line once its stopped
# rendering is verified live; until then it never matches, so it is never
# steered by this rule.
#
# Ledger: state/<task>.api-error-nudge, one `|`-separated line
#   <attempts>|<first-seen-epoch>|<last-attempt-epoch>|<record-name>|<escalated 0 or 1>
# written atomically, so a watcher restart neither resets nor repeats an
# attempt. bin/fm-teardown.sh removes it with the task.
#
# Tunables (env, for tests):
#   FM_API_ERROR_NUDGE_DELAYS        default "60 300 900"; one delay per attempt
#   FM_API_ERROR_NUDGE_SETTLE_SECS   default 60; wait after the last attempt
#
# Sourced by bin/fm-watch.sh and tests. No side effects on source.

FM_API_ERROR_NUDGE_DELAYS_DEFAULT='60 300 900'
FM_API_ERROR_NUDGE_SETTLE_DEFAULT=60
FM_API_ERROR_NUDGE_MESSAGE='Your previous turn ended on a transient model API error (overloaded, rate limited, or a connection failure), not by your choice. Continue the task from where it stopped.'

# Claude Code's composer placeholder after a retryable API failure.
FM_API_ERROR_CLAUDE_RESEND='Resend your message to try again'
# Retryable classes, matched case-insensitively on the text after `API Error:`.
FM_API_ERROR_RETRYABLE_RE='^[[:space:]]*5[0-9][0-9]([^0-9]|$)|529|overloaded|\(429\)|^[[:space:]]*429([^0-9]|$)|rate.?limit|connection (refused|error|reset|closed)|econnrefused|econnreset|etimedout|epipe|socket hang up|fetch failed|request timed out'

fm_api_error_nudge_delays() {
  local d=${FM_API_ERROR_NUDGE_DELAYS:-$FM_API_ERROR_NUDGE_DELAYS_DEFAULT} x out=''
  for x in $d; do
    case "$x" in ''|*[!0-9]*) printf '%s' "$FM_API_ERROR_NUDGE_DELAYS_DEFAULT"; return 0 ;; esac
    out="$out${out:+ }$x"
  done
  printf '%s' "${out:-$FM_API_ERROR_NUDGE_DELAYS_DEFAULT}"
}

fm_api_error_nudge_settle() {
  local s=${FM_API_ERROR_NUDGE_SETTLE_SECS:-$FM_API_ERROR_NUDGE_SETTLE_DEFAULT}
  case "$s" in ''|*[!0-9]*) s=$FM_API_ERROR_NUDGE_SETTLE_DEFAULT ;; esac
  printf '%s' "$s"
}

# Print the error text and return 0 when <capture>'s last output is a
# retryable API-error stop for <harness>; return 1 otherwise.
fm_api_error_stop_line() {  # <harness> <capture>
  case "$1" in
    claude*) _fm_api_error_claude "$2" ;;
    # Extension point: add a harness here with its live-verified rendering.
    *) return 1 ;;
  esac
}

# Claude Code: the composer is the last `❯` row directly under a rule row (a
# named session titles that rule, `───── <name> ─`). The
# transcript above it is split into blocks, each opened by a row that starts in
# column 0; a few-space indent continues the block, while a deeply indented row
# is right-aligned furniture (the effort hint) and is skipped. Only the LAST
# block counts, so an older error above a later prompt or answer never matches.
_fm_api_error_claude() {  # <capture>
  local nbsp out placeholder err body
  nbsp=$(printf '\302\240')
  out=$(printf '%s\n' "${1//$nbsp/ }" | awk -v resend="$FM_API_ERROR_CLAUDE_RESEND" '
    function indent(s) { return match(s, /^ +/) ? RLENGTH : 0 }
    { line[NR] = $0 }
    END {
      comp = 0
      for (i = NR; i > 1; i--) {
        if (index(line[i], "❯") == 1 && index(line[i - 1], "─") == 1) { comp = i; break }
      }
      top = comp ? comp - 2 : NR
      placeholder = 0
      if (comp) {
        c = substr(line[comp], length("❯") + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", c)
        if (c == resend) placeholder = 1
      }
      head = 0
      for (i = top; i >= 1; i--) {
        if (line[i] ~ /^[^[:space:]]/) { head = i; break }
      }
      err = ""
      if (head) {
        for (i = head; i <= top; i++) {
          n = indent(line[i])
          if (i > head && (n < 1 || n > 6)) continue
          t = line[i]
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", t)
          if (t == "") continue
          if (err == "" && index(t, "API Error:") == 0) continue
          if (err == "") t = substr(t, index(t, "API Error:"))
          err = err (err == "" ? "" : " ") t
        }
      }
      printf "%s|%s\n", placeholder, err
    }
  ') || return 1
  placeholder=${out%%|*}
  err=${out#*|}
  if [ -n "$err" ]; then
    body=${err#API Error:}
    case "$err" in *Retrying*) err='' ;; esac
    if [ -n "$err" ] && printf '%s\n' "$body" | grep -qiE "$FM_API_ERROR_RETRYABLE_RE"; then
      printf '%s' "$err"
      return 0
    fi
  fi
  if [ "$placeholder" = 1 ]; then
    printf '%s' "API error (composer shows: $FM_API_ERROR_CLAUDE_RESEND)"
    return 0
  fi
  return 1
}

fm_api_error_ledger_path() {  # <state-dir> <task>
  printf '%s/%s.api-error-nudge' "$1" "$2"
}

# Print the ledger's five `|`-separated fields, or fail when there is none.
fm_api_error_ledger_read() {  # <state-dir> <task>
  local f line
  f=$(fm_api_error_ledger_path "$1" "$2")
  [ -f "$f" ] || return 1
  IFS= read -r line < "$f" || [ -n "$line" ] || return 1
  printf '%s' "$line"
}

fm_api_error_ledger_write() {  # <state-dir> <task> <attempts> <first> <last> <record> <escalated>
  local f tmp
  f=$(fm_api_error_ledger_path "$1" "$2")
  tmp="$f.tmp.$$"
  printf '%s|%s|%s|%s|%s\n' "$3" "$4" "$5" "$6" "$7" > "$tmp" && mv -f "$tmp" "$f"
}

fm_api_error_reset() {  # <state-dir> <task>
  rm -f "$(fm_api_error_ledger_path "$1" "$2")"
}

# Reset the ledger when the worker acknowledged the episode's continue record:
# it read and moved it into handled/, so its model calls are succeeding again.
# 0 when the ledger was reset.
fm_api_error_reset_if_acknowledged() {  # <state-dir> <task>
  local line rec dir
  line=$(fm_api_error_ledger_read "$1" "$2") || return 1
  IFS='|' read -r _ _ _ rec _ <<< "$line"
  [ -n "$rec" ] || return 1
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -f "$dir/handled/$rec" ] && [ ! -f "$dir/$rec" ] || return 1
  fm_api_error_reset "$1" "$2"
}

# The next step for a task observed stopped on an API error at <now>. Starts
# the episode's ledger on first sight. Prints one of:
#   wait       an attempt or the escalation is not due yet
#   nudge      an attempt is due
#   escalate   every attempt was spent and the stop outlasted the settle time
#   quiet      firstmate was already woken for this episode
fm_api_error_next_action() {  # <state-dir> <task> <now>
  local state=$1 task=$2 now=$3 line attempts first last rec escalated delays anchor delay i=0
  if ! line=$(fm_api_error_ledger_read "$state" "$task"); then
    fm_api_error_ledger_write "$state" "$task" 0 "$now" 0 '' 0 || return 1
    line="0|$now|0||0"
  fi
  IFS='|' read -r attempts first last rec escalated <<< "$line"
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  case "$first" in ''|*[!0-9]*) first=$now ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$escalated" = 1 ]; then printf 'quiet'; return 0; fi
  delays=$(fm_api_error_nudge_delays)
  delay=''
  for anchor in $delays; do
    if [ "$i" -eq "$attempts" ]; then delay=$anchor; break; fi
    i=$((i + 1))
  done
  if [ -z "$delay" ]; then
    if [ $((now - last)) -ge "$(fm_api_error_nudge_settle)" ]; then printf 'escalate'; else printf 'wait'; fi
    return 0
  fi
  if [ "$attempts" -eq 0 ]; then anchor=$first; else anchor=$last; fi
  if [ $((now - anchor)) -ge "$delay" ]; then printf 'nudge'; else printf 'wait'; fi
}

# The continue record for this episode: the one the ledger names while it is
# still unread in the inbox, otherwise a fresh fire-and-forget record. Counts
# the attempt in the ledger BEFORE the caller rings, so a crash between the two
# loses at most one ring and never repeats an attempt. Prints the record path.
fm_api_error_record_attempt() {  # <state-dir> <task> <now>
  local state=$1 task=$2 now=$3 line attempts first last rec escalated dir path
  line=$(fm_api_error_ledger_read "$state" "$task") || line="0|$now|0||0"
  IFS='|' read -r attempts first last rec escalated <<< "$line"
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  dir=$(fm_task_inbox_dir "$state" "$task")
  if [ -n "$rec" ] && [ -f "$dir/$rec" ]; then
    path="$dir/$rec"
  else
    path=$(fm_task_inbox_write "$state" "$task" "$FM_API_ERROR_NUDGE_MESSAGE" fire-and-forget) || return 1
    rec=${path##*/}
  fi
  fm_api_error_ledger_write "$state" "$task" "$((attempts + 1))" "${first:-$now}" "$now" "$rec" 0 || return 1
  printf '%s' "$path"
}

fm_api_error_mark_escalated() {  # <state-dir> <task>
  local line attempts first last rec escalated
  line=$(fm_api_error_ledger_read "$1" "$2") || return 1
  IFS='|' read -r attempts first last rec escalated <<< "$line"
  fm_api_error_ledger_write "$1" "$2" "$attempts" "$first" "$last" "$rec" 1
}

fm_api_error_attempts() {  # <state-dir> <task>
  local line attempts
  line=$(fm_api_error_ledger_read "$1" "$2") || { printf '0'; return 0; }
  attempts=${line%%|*}
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  printf '%s' "$attempts"
}
